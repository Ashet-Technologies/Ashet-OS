//! Runs hosted kernels natively or through Wine on Linux.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("ashet-abi");
const config = @import("config.zig");
const diagnostics = @import("diagnostics.zig");
const dsl = @import("dsl.zig");
const image = @import("image.zig");
const protocol = @import("hosted_protocol.zig");

const Io = std.Io;
const linux = std.os.linux;

const poll_ms = 10;
const shutdown_timeout_ms = 5_000;

pub const Hosted = struct {
    pub const health_interval_ms = 0;

    io: Io,
    child: std.process.Child,
    pidfd: if (builtin.os.tag == .linux) std.posix.fd_t else void,
    input_pipe: ?Io.File,
    console: Io.File,

    screen: ?Screen,

    error_buffer: [128]u8 = undefined,
    error_detail: ?[]const u8 = null,

    pub fn start(
        self: *Hosted,
        io: Io,
        allocator: std.mem.Allocator,
        env: *std.process.Environ.Map,
        profile: config.Config,
        dir: Io.Dir,
        _: []const u8,
    ) !void {
        const target = profile.driver.hosted;
        const mode = target.launch_mode(builtin.os.tag) orelse return error.UnsupportedHostedTarget;

        const console = dir.createFile(io, "console.log", .{ .read = true }) catch |err| {
            return diagnostics.path_error("create console log", "console.log", err);
        };
        errdefer console.close(io);

        // The Windows kernel expects Windows handles. Only the native Linux
        // kernel uses the runner's inherited file descriptors.
        const transport: ?NativeTransport = if (builtin.os.tag == .linux and mode == .native_linux)
            try NativeTransport.open(io, target.size.?)
        else
            null;
        defer if (transport) |t| {
            t.screen_writer.close(io);
            t.input_reader.close(io);
        };
        errdefer if (transport) |t| {
            t.screen.close(io);
            t.input_writer.close(io);
        };

        const screen_handle: ?usize = if (builtin.os.tag == .linux and transport != null)
            @intCast(transport.?.screen_writer.handle)
        else
            null;
        const args = try profile.hosted_argv(allocator, mode, screen_handle);
        defer allocator.free(args);
        defer if (transport != null) allocator.free(args[args.len - 2]);

        // An argv[0] without a slash is resolved through PATH by spawn.
        var child = std.process.spawn(io, .{
            .argv = args,
            .environ_map = env,
            .inherit_files = if (transport) |t| &.{t.screen_writer} else &.{},
            .stdin = if (transport) |t| .{ .file = t.input_reader } else .ignore,
            .stdout = .ignore,
            .stderr = .{ .file = console },
        }) catch |err| {
            if (mode == .wine) {
                return diagnostics.path_error("launch Wine from PATH", args[0], err);
            }
            return diagnostics.path_error("launch hosted kernel", profile.executable, err);
        };
        errdefer force_reap(io, &child);

        const pidfd = if (builtin.os.tag == .linux) blk: {
            const fd = linux.pidfd_open(child.id.?, 0);
            switch (linux.errno(fd)) {
                .SUCCESS => break :blk @as(std.posix.fd_t, @intCast(fd)),
                .NOSYS => return error.HostedProcessMonitoringUnavailable,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        } else {};

        self.* = .{
            .io = io,
            .child = child,
            .pidfd = pidfd,
            .input_pipe = if (transport) |t| t.input_writer else null,
            .console = console,
            .screen = if (transport) |t| t.screen else null,
        };
    }

    pub fn deinit(self: *Hosted) void {
        self.close_input();
        force_reap(self.io, &self.child);
        if (builtin.os.tag == .linux) _ = linux.close(self.pidfd);
        if (self.screen) |screen| screen.close(self.io);
        self.console.close(self.io);
    }

    pub fn connect(self: *Hosted, deadline: i64) !void {
        try self.check(deadline);
    }

    pub fn finish(self: *Hosted) !void {
        const deadline = self.now() +| shutdown_timeout_ms;
        try self.check(deadline);

        if (self.input_pipe == null) {
            force_reap(self.io, &self.child);
            return;
        }
        self.close_input();
        const exited = try self.wait_for_exit(deadline);
        if (!exited) {
            return error.HostedShutdownTimeout;
        }
        try self.reap(false);
    }

    pub fn check(self: *Hosted, _: i64) !void {
        if (self.child.id == null) {
            return error.HostedKernelExited;
        }

        const exited = try self.wait_for_exit(self.now());
        if (exited) {
            try self.reap(true);
        }
    }

    pub fn now(self: *Hosted) i64 {
        return Io.Clock.awake.now(self.io).toMilliseconds();
    }

    pub fn sleep(self: *Hosted, ms: i64) !void {
        try Io.sleep(self.io, .fromMilliseconds(ms), .awake);
    }

    pub fn console_size(self: *Hosted) !u64 {
        return self.console.length(self.io);
    }

    pub fn read_console(self: *Hosted, offset: u64, buffer: []u8) !usize {
        // Positional reads leave stderr's write offset in the child alone.
        return self.console.readPositional(self.io, &.{buffer}, offset);
    }

    pub fn validate_key(_: *Hosted, _: abi.KeyUsageCode) !void {}

    pub fn key(self: *Hosted, usage: abi.KeyUsageCode, down: bool, deadline: i64) !void {
        try self.send(.{ .key = .{ .usage = usage, .down = down } }, deadline);
    }

    pub fn motion(self: *Hosted, delta: dsl.Delta, deadline: i64) !void {
        try self.send(.{ .motion = .{ .x = @intCast(delta.x), .y = @intCast(delta.y) } }, deadline);
    }

    pub fn button(self: *Hosted, name: dsl.Button, down: bool, deadline: i64) !void {
        const code: abi.MouseButton = switch (name) {
            .left => .left,
            .middle => .middle,
            .right => .right,
        };
        try self.send(.{ .button = .{ .button = code, .down = down } }, deadline);
    }

    pub fn wheel(self: *Hosted, delta: dsl.Delta, deadline: i64) !void {
        try self.send(.{ .scroll = .{ .x = @intCast(delta.x), .y = @intCast(delta.y) } }, deadline);
    }

    pub fn capture(self: *Hosted, allocator: std.mem.Allocator, deadline: i64) !image.Capture {
        const screen = self.screen orelse return error.HostedScreenshotUnavailable;
        const pixels = try allocator.alloc(u8, screen.size.pixel_count());
        errdefer allocator.free(pixels);

        while (self.now() < deadline) {
            try self.check(deadline);
            const ready = try screen.copy_frame(self.io, pixels);
            if (ready) {
                return .{
                    .frame = .{ .ashet = .{
                        .width = screen.size.width,
                        .height = screen.size.height,
                        .pixels = pixels,
                    } },
                    .storage = pixels,
                };
            }
            try self.pause_until(deadline);
        }

        return error.HostedScreenshotTimeout;
    }

    fn send(self: *Hosted, event: protocol.Input, deadline: i64) !void {
        if (self.screen == null) return error.HostedInputUnavailable;
        const pipe = self.input_pipe orelse return error.HostedInputClosed;
        const record = event.encode();

        // Each record fits in one atomic pipe write. A full nonblocking pipe
        // returns WouldBlock without consuming any bytes.
        while (self.now() < deadline) {
            const len = pipe.writeStreaming(self.io, &.{}, &.{&record}, 1) catch |err| switch (err) {
                error.WouldBlock => {
                    try self.check(deadline);
                    try self.pause_until(deadline);
                    continue;
                },
                error.BrokenPipe => {
                    try self.check(deadline);
                    return error.HostedInputClosed;
                },
                else => return err,
            };
            if (len != record.len) {
                return error.HostedPartialInputWrite;
            }
            return;
        }

        return error.HostedInputTimeout;
    }

    fn pause_until(self: *Hosted, deadline: i64) !void {
        const remaining = deadline - self.now();
        if (remaining > 0) {
            try self.sleep(@min(poll_ms, remaining));
        }
    }

    fn wait_for_exit(self: *Hosted, deadline: i64) !bool {
        if (builtin.os.tag == .windows) {
            const windows = std.os.windows;
            // NT waits use negative 100 ns units for relative deadlines.
            const remaining = std.math.clamp(deadline - self.now(), 0, std.math.maxInt(i32));
            const timeout: windows.LARGE_INTEGER = -remaining * 10_000;
            return switch (windows.ntdll.NtWaitForSingleObject(self.child.id.?, .FALSE, &timeout)) {
                .WAIT_0 => true,
                .TIMEOUT => false,
                else => |status| windows.unexpectedStatus(status),
            };
        }
        if (builtin.os.tag != .linux) return error.UnsupportedHostedTarget;

        var fds = [_]linux.pollfd{.{ .fd = self.pidfd, .events = linux.POLL.IN, .revents = 0 }};
        while (true) {
            const remaining: i32 = @intCast(std.math.clamp(deadline - self.now(), 0, std.math.maxInt(i32)));
            const ready = linux.poll(&fds, fds.len, remaining);
            switch (linux.errno(ready)) {
                .SUCCESS => return ready != 0,
                .INTR => {
                    if (remaining == 0) {
                        return false;
                    }
                },
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }

    fn reap(self: *Hosted, unexpected: bool) !void {
        const term = try self.child.wait(self.io);
        if (unexpected or !term.success()) {
            self.error_detail = std.fmt.bufPrint(&self.error_buffer, "{f}", .{term}) catch null;
            return error.HostedKernelExited;
        }
    }

    fn close_input(self: *Hosted) void {
        if (self.input_pipe) |pipe| {
            pipe.close(self.io);
            self.input_pipe = null;
        }
    }
};

const Screen = struct {
    size: protocol.ScreenSize,
    file: Io.File,
    data: []align(std.heap.page_size_min) const u8,

    fn close(self: Screen, io: Io) void {
        if (builtin.os.tag == .linux) std.posix.munmap(self.data);
        self.file.close(io);
    }

    fn copy_frame(self: Screen, io: Io, pixels: []u8) !bool {
        const locked = try self.file.tryLock(io, .shared);
        if (!locked) {
            return false;
        }
        defer self.file.unlock(io);

        const header = self.data[0..protocol.Screen.header_size];
        if (!protocol.Screen.published(header)) {
            return false;
        }
        @memcpy(pixels, self.data[protocol.Screen.header_size..]);
        return true;
    }
};

const NativeTransport = struct {
    screen: Screen,
    screen_writer: Io.File,
    input_reader: Io.File,
    input_writer: Io.File,

    fn open(io: Io, size: protocol.ScreenSize) !NativeTransport {
        const screen_len = protocol.Screen.header_size + size.pixel_count();
        const screen_fd = try std.posix.memfd_create("ashet-test-screen", linux.MFD.CLOEXEC);
        const writable_screen: Io.File = .{ .handle = screen_fd, .flags = .{ .nonblocking = false } };
        errdefer writable_screen.close(io);

        try writable_screen.setLength(io, screen_len);
        var header: [protocol.Screen.header_size]u8 = undefined;
        protocol.Screen.initialize(&header, size);
        try writable_screen.writePositionalAll(io, &header, 0);

        // flock locks belong to the open file description, so the parent and
        // child must use independently opened handles to the same memory.
        var path_buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "/proc/self/fd/{d}", .{screen_fd});
        const screen_file = Io.Dir.openFileAbsolute(io, path, .{}) catch |err| {
            return diagnostics.path_error("open shared screen", path, err);
        };
        errdefer screen_file.close(io);
        const screen = try std.posix.mmap(null, screen_len, .{ .READ = true }, .{ .TYPE = .SHARED }, screen_file.handle, 0);
        errdefer std.posix.munmap(screen);

        const read_end, const write_end = try open_input_pipe();
        return .{
            .screen = .{ .size = size, .file = screen_file, .data = screen },
            .screen_writer = writable_screen,
            .input_reader = read_end,
            .input_writer = write_end,
        };
    }
};

fn open_input_pipe() !struct { Io.File, Io.File } {
    var handles: [2]std.posix.fd_t = undefined;
    switch (linux.errno(linux.pipe2(&handles, .{ .CLOEXEC = true }))) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    errdefer {
        _ = linux.close(handles[0]);
        _ = linux.close(handles[1]);
    }

    // The guest reads on an I/O worker. Only the runner's end needs to make
    // writes nonblocking so the script deadline can still expire.
    const flags: linux.O = .{ .NONBLOCK = true };
    const flag_bits: u32 = @bitCast(flags);
    switch (linux.errno(linux.fcntl(handles[1], linux.F.SETFL, flag_bits))) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }

    return .{
        .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
        .{ .handle = handles[1], .flags = .{ .nonblocking = true } },
    };
}

fn force_reap(io: Io, child: *std.process.Child) void {
    const id = child.id orelse return;
    switch (builtin.os.tag) {
        .linux => {
            // A timed-out process may be stopped or unable to handle SIGTERM.
            _ = linux.kill(id, .KILL);
        },
        .windows => {
            _ = std.os.windows.ntdll.NtTerminateProcess(id, .SUCCESS);
        },
        else => unreachable,
    }
    _ = child.wait(io) catch {};
}
