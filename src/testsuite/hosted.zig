//! Runs the native Linux kernel with a shared screen and an input pipe.

const std = @import("std");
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
    pidfd: std.posix.fd_t,
    input_pipe: ?Io.File,
    console: Io.File,

    size: protocol.ScreenSize,
    screen_file: Io.File,
    screen: []align(std.heap.page_size_min) const u8,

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
        const console = dir.createFile(io, "console.log", .{ .read = true }) catch |err| {
            return diagnostics.path_error("create console log", "console.log", err);
        };
        errdefer console.close(io);

        const size = profile.driver.hosted;
        const screen_len = protocol.Screen.header_size + size.pixel_count();
        const screen_fd = try std.posix.memfd_create("ashet-test-screen", linux.MFD.CLOEXEC);
        const writable_screen: Io.File = .{ .handle = screen_fd, .flags = .{ .nonblocking = false } };
        defer writable_screen.close(io);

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
        defer read_end.close(io);
        errdefer write_end.close(io);

        const args = try profile.hosted_argv(allocator, @intCast(screen_fd));
        defer allocator.free(args);
        defer allocator.free(args[args.len - 2]);

        var child = std.process.spawn(io, .{
            .argv = args,
            .environ_map = env,
            .inherit_files = &.{writable_screen},
            .stdin = .{ .file = read_end },
            .stdout = .ignore,
            .stderr = .{ .file = console },
        }) catch |err| {
            return diagnostics.path_error("launch hosted kernel", profile.executable, err);
        };
        errdefer force_reap(io, &child);

        const pidfd = linux.pidfd_open(child.id.?, 0);
        switch (linux.errno(pidfd)) {
            .SUCCESS => {},
            .NOSYS => return error.HostedProcessMonitoringUnavailable,
            else => |err| return std.posix.unexpectedErrno(err),
        }

        self.* = .{
            .io = io,
            .child = child,
            .pidfd = @intCast(pidfd),
            .input_pipe = write_end,
            .console = console,
            .size = size,
            .screen_file = screen_file,
            .screen = screen,
        };
    }

    pub fn deinit(self: *Hosted) void {
        self.close_input();
        force_reap(self.io, &self.child);
        _ = linux.close(self.pidfd);
        std.posix.munmap(self.screen);
        self.screen_file.close(self.io);
        self.console.close(self.io);
    }

    pub fn connect(self: *Hosted, deadline: i64) !void {
        try self.check(deadline);
    }

    pub fn finish(self: *Hosted) !void {
        const deadline = self.now() +| shutdown_timeout_ms;
        try self.check(deadline);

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
        const pixels = try allocator.alloc(u8, self.size.pixel_count());
        errdefer allocator.free(pixels);

        while (self.now() < deadline) {
            try self.check(deadline);
            const ready = try self.copy_frame(pixels);
            if (ready) {
                return .{
                    .frame = .{ .ashet = .{
                        .width = self.size.width,
                        .height = self.size.height,
                        .pixels = pixels,
                    } },
                    .storage = pixels,
                };
            }
            try self.pause_until(deadline);
        }

        return error.HostedScreenshotTimeout;
    }

    fn copy_frame(self: *Hosted, pixels: []u8) !bool {
        const locked = try self.screen_file.tryLock(self.io, .shared);
        if (!locked) {
            return false;
        }
        defer self.screen_file.unlock(self.io);

        const header = self.screen[0..protocol.Screen.header_size];
        if (!protocol.Screen.published(header)) {
            return false;
        }
        @memcpy(pixels, self.screen[protocol.Screen.header_size..]);
        return true;
    }

    fn send(self: *Hosted, event: protocol.Input, deadline: i64) !void {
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
    const pid = child.id orelse return;

    // A timed-out process may be stopped or unable to handle normal shutdown.
    // The PID still belongs to this child until it has been reaped.
    _ = linux.kill(pid, .KILL);
    _ = child.wait(io) catch {};
}
