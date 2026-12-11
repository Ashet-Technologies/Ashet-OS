//! Runs QEMU with separate Unix sockets for QMP, syslog, and optional RPC.

const std = @import("std");
const abi = @import("ashet-abi");
const zqmp = @import("zqmp");
const config = @import("config.zig");
const diagnostics = @import("diagnostics.zig");
const dsl = @import("dsl.zig");
const image = @import("image.zig");

const Io = std.Io;
const net = Io.net;
const Input = zqmp.qapi.types.InputEvent;
const QKey = zqmp.qapi.types.QKeyCode;
const QButton = zqmp.qapi.types.InputButton;

const command_timeout = 5_000;
pub const log_name = "qemu.log";

pub const Qemu = struct {
    pub const health_interval_ms = 250;

    io: Io,
    allocator: std.mem.Allocator,
    dir: Io.Dir,
    console: Io.File,
    child: std.process.Child,

    screenshot_path: []const u8,
    socket_dir: []const u8,
    syslog_listener: net.Server,
    qmp_listener: net.Server,
    serial_listener: ?net.Server,
    syslog: ?net.Stream = null,
    qmp_stream: ?net.Stream = null,
    serial: ?net.Stream = null,

    console_drain: ?Io.Future(anyerror!void) = null,
    console_mutex: Io.Mutex = .init,
    console_error: ?anyerror = null,

    read_buffer: [8192]u8 = undefined,
    write_buffer: [4096]u8 = undefined,
    reader: net.Stream.Reader = undefined,
    writer: net.Stream.Writer = undefined,
    client: zqmp.Client = undefined,

    // Keep diagnostics available after the parsed QMP message is freed.
    error_buffer: [512]u8 = undefined,
    error_detail: ?[]const u8 = null,

    pub fn start(
        self: *Qemu,
        io: Io,
        allocator: std.mem.Allocator,
        env: *std.process.Environ.Map,
        profile: config.Config,
        run_dir: Io.Dir,
        scratch_path: []const u8,
        enable_rpc: bool,
    ) !void {
        const console = run_dir.createFile(io, "console.log", .{ .read = true }) catch |err| {
            return diagnostics.path_error("create console log", "console.log", err);
        };
        errdefer console.close(io);

        const qemu_log = run_dir.createFile(io, log_name, .{}) catch |err| {
            return diagnostics.path_error("create QEMU log", log_name, err);
        };
        defer qemu_log.close(io);

        const screenshot_path = try std.fs.path.join(allocator, &.{ scratch_path, "screen.ppm" });
        errdefer allocator.free(screenshot_path);

        const socket_dir = try create_socket_directory(io, allocator);
        errdefer remove_socket_directory(io, allocator, socket_dir);

        // Bind before launch so QEMU can connect as soon as its devices start.
        var syslog = try listen(io, allocator, socket_dir, "syslog");
        errdefer syslog.server.deinit(io);
        defer allocator.free(syslog.descriptor);

        var qmp = try listen(io, allocator, socket_dir, "qmp");
        errdefer qmp.server.deinit(io);
        defer allocator.free(qmp.descriptor);

        var serial = if (enable_rpc and profile.has_rpc) try listen(io, allocator, socket_dir, "rpc") else null;
        errdefer if (serial) |*listener| listener.server.deinit(io);
        defer if (serial) |listener| allocator.free(listener.descriptor);

        const args = try profile.argv(allocator, syslog.descriptor, qmp.descriptor, if (serial) |listener| listener.descriptor else null);
        defer allocator.free(args);

        const child = std.process.spawn(io, .{
            .argv = args,
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .{ .file = qemu_log },
            .stderr = .{ .file = qemu_log },
        }) catch |err| {
            return diagnostics.path_error("launch QEMU executable", profile.executable, err);
        };

        self.* = .{
            .io = io,
            .allocator = allocator,
            .dir = run_dir,
            .console = console,
            .screenshot_path = screenshot_path,
            .socket_dir = socket_dir,
            .syslog_listener = syslog.server,
            .qmp_listener = qmp.server,
            .serial_listener = if (serial) |listener| listener.server else null,
            .child = child,
        };
    }

    pub fn deinit(self: *Qemu) void {
        self.child.kill(self.io);

        // Join the reader before closing either the socket or the log file it uses.
        if (self.console_drain) |*drain| {
            drain.cancel(self.io) catch {};
        }
        if (self.syslog) |stream| {
            stream.close(self.io);
        }
        if (self.qmp_stream) |stream| {
            stream.close(self.io);
        }
        if (self.serial) |stream| {
            stream.close(self.io);
        }
        if (self.serial_listener) |*listener| {
            listener.deinit(self.io);
        }

        self.syslog_listener.deinit(self.io);
        self.qmp_listener.deinit(self.io);
        self.console.close(self.io);
        remove_socket_directory(self.io, self.allocator, self.socket_dir);
        self.allocator.free(self.screenshot_path);
    }

    pub fn now(self: *Qemu) i64 {
        return Io.Clock.awake.now(self.io).toMilliseconds();
    }

    pub fn sleep(self: *Qemu, ms: i64) !void {
        try Io.sleep(self.io, .fromMilliseconds(ms), .awake);
    }

    pub fn console_size(self: *Qemu) !u64 {
        self.console_mutex.lockUncancelable(self.io);
        const failure = self.console_error;
        self.console_mutex.unlock(self.io);

        if (failure) |err| {
            return err;
        }

        return self.console.length(self.io);
    }

    pub fn read_console(self: *Qemu, offset: u64, buffer: []u8) !usize {
        return self.console.readPositional(self.io, &.{buffer}, offset);
    }

    pub fn connect(self: *Qemu, deadline: i64) !void {
        try self.timed(deadline, error.SyslogConnectTimeout, accept, .{ self, &self.syslog_listener, &self.syslog });
        self.console_drain = try Io.concurrent(self.io, drain_console, .{self});

        try self.timed(deadline, error.QmpConnectTimeout, accept, .{ self, &self.qmp_listener, &self.qmp_stream });
        const stream = self.qmp_stream.?;
        self.reader = stream.reader(self.io, &self.read_buffer);
        self.writer = stream.writer(self.io, &self.write_buffer);
        self.client = .init(&self.reader.interface, &self.writer.interface);

        try self.timed(self.command_deadline(deadline), error.QmpTimeout, read_greeting, .{self});
        try self.request(.qmp_capabilities, .{}, deadline);
        if (self.serial_listener) |*listener| {
            try self.timed(deadline, error.RpcConnectTimeout, accept, .{ self, listener, &self.serial });
        }
    }

    /// Transfers ownership of the connected serial stream to the RPC client.
    pub fn take_serial(self: *Qemu) ?net.Stream {
        const stream = self.serial;
        self.serial = null;
        return stream;
    }

    pub fn finish(self: *Qemu) !void {
        const deadline = self.now() +| command_timeout;
        try self.request(.quit, .{}, deadline);
        try self.timed(deadline, error.QmpTimeout, wait_child, .{self});
        try self.timed(deadline, error.SyslogDrainTimeout, wait_console, .{self});
    }

    pub fn check(self: *Qemu, deadline: i64) !void {
        try self.request(.@"query-status", .{}, deadline);
    }

    pub fn motion(self: *Qemu, delta: dsl.Delta, deadline: i64) !void {
        var storage: [2]Input = undefined;
        var events: std.ArrayList(Input) = .initBuffer(&storage);

        if (delta.x != 0) {
            events.appendAssumeCapacity(motion_event(.x, delta.x));
        }
        if (delta.y != 0) {
            events.appendAssumeCapacity(motion_event(.y, delta.y));
        }

        try self.input(events.items, deadline);
    }

    pub fn button(self: *Qemu, name: dsl.Button, down: bool, deadline: i64) !void {
        const code = switch (name) {
            .left => QButton.left,
            .middle => QButton.middle,
            .right => QButton.right,
        };

        try self.input(&.{button_event(code, down)}, deadline);
    }

    pub fn wheel(self: *Qemu, delta: dsl.Delta, deadline: i64) !void {
        var storage: [2]Input = undefined;
        var events: std.ArrayList(Input) = .initBuffer(&storage);

        if (delta.x != 0) {
            const code: QButton = if (delta.x < 0)
                .@"wheel-left"
            else
                .@"wheel-right";
            events.appendAssumeCapacity(button_event(code, true));
        }
        if (delta.y != 0) {
            const code: QButton = if (delta.y < 0)
                .@"wheel-up"
            else
                .@"wheel-down";
            events.appendAssumeCapacity(button_event(code, true));
        }

        // QMP represents wheel steps as button presses and releases.
        try self.input(events.items, deadline);
        for (events.items) |*event| {
            event.variant.btn.data.down = false;
        }

        try self.input(events.items, deadline);
    }

    pub fn validate_key(_: *Qemu, usage: abi.KeyUsageCode) !void {
        _ = try qkey(usage);
    }

    pub fn key(self: *Qemu, usage: abi.KeyUsageCode, down: bool, deadline: i64) !void {
        const code = try qkey(usage);
        const event: Input = .{
            .common = .{},
            .variant = .{
                .key = .{
                    .data = .{
                        .key = .{
                            .common = .{},
                            .variant = .{ .qcode = .{ .data = code } },
                        },
                        .down = down,
                    },
                },
            },
        };

        try self.input(&.{event}, deadline);
    }

    pub fn capture(self: *Qemu, allocator: std.mem.Allocator, deadline: i64) !image.Capture {
        const ppm = ".scratch/screen.ppm";
        defer self.dir.deleteFile(self.io, ppm) catch {};

        try self.request(.screendump, .{ .filename = self.screenshot_path, .format = .ppm }, deadline);

        const bytes = self.dir.readFileAlloc(self.io, ppm, allocator, .limited(64 * 1024 * 1024)) catch |err| {
            self.error_detail = std.fmt.bufPrint(&self.error_buffer, "reading QEMU screenshot \"{f}\"", .{
                std.zig.fmtString(self.screenshot_path),
            }) catch self.screenshot_path;
            return err;
        };
        errdefer allocator.free(bytes);

        return .{ .frame = .{ .rgb = try image.Rgb.from_ppm(bytes) }, .storage = bytes };
    }

    fn input(self: *Qemu, events: []const Input, deadline: i64) !void {
        try self.request(.@"input-send-event", .{ .events = events }, deadline);
    }

    fn request(self: *Qemu, comptime command: zqmp.Command, args: zqmp.Args(command), deadline: i64) !void {
        const Request = struct {
            fn run(backend: *Qemu, payload: zqmp.Args(command)) anyerror!void {
                try backend.exchange(command, payload);
            }
        };

        try self.timed(self.command_deadline(deadline), error.QmpTimeout, Request.run, .{ self, args });
    }

    fn exchange(self: *Qemu, comptime command: zqmp.Command, args: zqmp.Args(command)) !void {
        _ = try self.client.send(command, args);

        while (true) {
            var message = try self.client.read(self.allocator);
            defer message.deinit();

            // Unsolicited events can arrive before the command reply.
            switch (message.value) {
                .event => |event| {
                    if (command != .quit and event.data == .SHUTDOWN) {
                        return error.GuestShutdown;
                    }
                },
                .reply => |reply| return self.check_reply(command, reply),
                .greeting => return error.UnexpectedQmpReply,
            }
        }
    }

    fn check_reply(self: *Qemu, comptime command: zqmp.Command, reply: zqmp.Reply) !void {
        switch (reply.result) {
            .failure => |details| {
                self.error_detail = std.fmt.bufPrint(&self.error_buffer, "{s}: {s}: {s}", .{
                    @tagName(command),
                    details.class,
                    details.desc,
                }) catch @tagName(command);
                return error.QmpCommandFailed;
            },
            .success => |result| {
                if (command == .@"query-status" and !result.@"query-status".running) {
                    self.error_detail = @tagName(result.@"query-status".status);
                    return error.GuestStopped;
                }
            },
            .untyped => return error.UnexpectedQmpReply,
        }
    }

    fn accept(self: *Qemu, server: *net.Server, stream: *?net.Stream) anyerror!void {
        // Store the connection where cleanup can find it even if the deadline
        // fires just as accept completes.
        stream.* = try server.accept(self.io);
    }

    fn drain_console(self: *Qemu) anyerror!void {
        self.copy_console() catch |err| {
            if (err != error.Canceled) {
                self.console_mutex.lockUncancelable(self.io);
                self.console_error = err;
                self.console_mutex.unlock(self.io);
            }
            return err;
        };
    }

    fn copy_console(self: *Qemu) !void {
        const stream = self.syslog.?;
        var buffer: [4096]u8 = undefined;
        var buffers = [_][]u8{&buffer};

        while (true) {
            const len = try stream.read(self.io, &buffers);
            if (len == 0) {
                return;
            }

            // Write chunks immediately so each console cursor can see startup
            // output and partial lines while QEMU is still running.
            try self.console.writeStreamingAll(self.io, buffer[0..len]);
        }
    }

    fn wait_console(self: *Qemu) anyerror!void {
        const drain = &self.console_drain.?;
        try drain.await(self.io);
    }

    fn read_greeting(self: *Qemu) anyerror!void {
        var message = try self.client.read(self.allocator);
        defer message.deinit();

        if (message.value != .greeting) {
            return error.UnexpectedQmpReply;
        }
    }

    fn wait_child(self: *Qemu) anyerror!void {
        const result = try self.child.wait(self.io);

        if (!result.success()) {
            return error.QemuExitFailed;
        }
    }

    fn command_deadline(self: *Qemu, deadline: i64) i64 {
        return @min(deadline, self.now() +| command_timeout);
    }

    fn timed(
        self: *Qemu,
        deadline: i64,
        timeout: anyerror,
        function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) !void {
        const remaining = deadline - self.now();
        if (remaining <= 0) {
            return timeout;
        }

        const Outcome = union(enum) {
            operation: anyerror!void,
            timer: anyerror!void,
        };

        var results: [2]Outcome = undefined;
        var select: Io.Select(Outcome) = .init(self.io, &results);

        // Cancel the other task before releasing the stack-backed result buffer.
        defer select.cancelDiscard();
        try select.concurrent(.operation, function, args);
        try select.concurrent(.timer, sleep, .{ self, remaining });

        switch (try select.await()) {
            .operation => |result| try result,
            .timer => |result| {
                try result;
                return timeout;
            },
        }
    }
};

const Listener = struct {
    server: net.Server,
    descriptor: []const u8,
};

fn listen(io: Io, allocator: std.mem.Allocator, dir: []const u8, name: []const u8) !Listener {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);

    const address = try net.UnixAddress.init(path);
    const descriptor = try std.fmt.allocPrint(allocator, "unix:{s},server=off", .{path});
    errdefer allocator.free(descriptor);

    const server = address.listen(io, .{}) catch |err| {
        return diagnostics.path_error("bind QEMU socket", path, err);
    };
    return .{ .server = server, .descriptor = descriptor };
}

fn create_socket_directory(io: Io, allocator: std.mem.Allocator) ![]const u8 {
    if (comptime !@hasDecl(Io.Dir.Permissions, "fromMode")) {
        return error.UnixSocketsUnavailable;
    }
    const permissions = Io.Dir.Permissions.fromMode(0o700);

    // Keep the address short even when the artifact directory has a long path.
    while (true) {
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        const path = try std.fmt.allocPrint(allocator, "/tmp/ashet-qemu-{s}", .{&std.fmt.hex(nonce)});

        Io.Dir.createDirAbsolute(io, path, permissions) catch |err| {
            defer allocator.free(path);
            if (err == error.PathAlreadyExists) {
                continue;
            }
            return diagnostics.path_error("create QEMU socket directory", path, err);
        };

        return path;
    }
}

fn remove_socket_directory(io: Io, allocator: std.mem.Allocator, path: []const u8) void {
    defer allocator.free(path);
    Io.Dir.cwd().deleteTree(io, path) catch {};
}

fn motion_event(axis: zqmp.qapi.types.InputAxis, value: i32) Input {
    return .{
        .common = .{},
        .variant = .{ .rel = .{ .data = .{ .axis = axis, .value = value } } },
    };
}

fn button_event(code: QButton, down: bool) Input {
    return .{
        .common = .{},
        .variant = .{ .btn = .{ .data = .{ .button = code, .down = down } } },
    };
}

fn qkey(usage: abi.KeyUsageCode) !QKey {
    // QMP uses different names for these physical keys.
    return switch (usage) {
        .enter => .ret,
        .escape => .esc,
        .space => .spc,
        .left_shift => .shift,
        .right_shift => .shift_r,
        .left_alt => .alt,
        .right_alt => .alt_r,
        .left_control => .ctrl,
        .right_control => .ctrl_r,
        .left_gui => .meta_l,
        .right_gui => .meta_r,
        .square_bracket_open => .bracket_left,
        .square_bracket_close => .bracket_right,
        .equals => .equal,
        .period => .dot,
        .kp_period => .kp_decimal,
        .non_us_backslash => .less,
        .non_us_hash => .backslash,
        .print_screen => .print,
        .page_up => .pgup,
        .page_down => .pgdn,
        .left_arrow => .left,
        .right_arrow => .right,
        .up_arrow => .up,
        .down_arrow => .down,
        else => std.meta.stringToEnum(QKey, @tagName(usage)) orelse error.UnsupportedKey,
    };
}
