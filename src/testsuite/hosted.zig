//! Runs hosted kernels natively or through Wine on Linux.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("ashet-abi");
const config = @import("config.zig");
const diagnostics = @import("diagnostics.zig");
const dsl = @import("dsl.zig");
const image = @import("image.zig");

const Io = std.Io;
const net = Io.net;
const linux = std.os.linux;

const poll_ms = 10;
const InputKind = enum(u8) { key = 1, motion = 2, button = 3, scroll = 4 };

pub const Hosted = struct {
    pub const health_interval_ms = 0;

    io: Io,
    child: std.process.Child,
    pidfd: if (builtin.os.tag == .linux) std.posix.fd_t else void,
    allocator: std.mem.Allocator,
    console: Io.File,

    input_listener: ?net.Server,
    video_listener: ?net.Server,
    serial_listener: ?net.Server,
    input: ?net.Stream = null,
    video: ?net.Stream = null,
    serial: ?net.Stream = null,
    video_reader: ?Io.Future(void) = null,
    screen: Screen,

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
        enable_rpc: bool,
    ) !void {
        const target = profile.driver.hosted;
        const mode = target.launch_mode(builtin.os.tag) orelse return error.UnsupportedHostedTarget;

        const console = dir.createFile(io, "console.log", .{ .read = true }) catch |err| {
            return diagnostics.path_error("create console log", "console.log", err);
        };
        errdefer console.close(io);

        const size = target.size.?;
        var screen = try Screen.init(allocator, size);
        errdefer screen.deinit(allocator);
        const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
        var input_listener = try loopback.listen(io, .{ .kernel_backlog = 1 });
        errdefer input_listener.deinit(io);
        var video_listener = try loopback.listen(io, .{ .kernel_backlog = 1 });
        errdefer video_listener.deinit(io);
        var serial_listener = if (enable_rpc) try loopback.listen(io, .{ .kernel_backlog = 1 }) else null;
        errdefer if (serial_listener) |*listener| listener.deinit(io);

        var args_arena = std.heap.ArenaAllocator.init(allocator);
        defer args_arena.deinit();
        const serial_port = if (serial_listener) |listener| listener.socket.address.getPort() else null;
        const args = try profile.hosted_argv(args_arena.allocator(), mode, input_listener.socket.address, video_listener.socket.address, serial_port);

        // An argv[0] without a slash is resolved through PATH by spawn.
        var child = std.process.spawn(io, .{
            .argv = args,
            .environ_map = env,
            .stdin = .ignore,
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
            .allocator = allocator,
            .console = console,
            .input_listener = input_listener,
            .video_listener = video_listener,
            .serial_listener = serial_listener,
            .screen = screen,
        };
    }

    pub fn deinit(self: *Hosted) void {
        force_reap(self.io, &self.child);
        if (self.video_reader) |*reader| reader.cancel(self.io);
        if (self.video) |stream| stream.close(self.io);
        if (self.input) |stream| stream.close(self.io);
        if (self.serial) |stream| stream.close(self.io);
        if (self.input_listener) |*listener| listener.deinit(self.io);
        if (self.video_listener) |*listener| listener.deinit(self.io);
        if (self.serial_listener) |*listener| listener.deinit(self.io);
        if (builtin.os.tag == .linux) _ = linux.close(self.pidfd);
        self.screen.deinit(self.allocator);
        self.console.close(self.io);
    }

    pub fn connect(self: *Hosted, deadline: i64) !void {
        self.input = try self.accept_device(&self.input_listener, deadline);
        self.video = try self.accept_device(&self.video_listener, deadline);
        self.video_reader = try self.io.concurrent(Screen.read_frames, .{ &self.screen, self.io, self.video.? });
        if (self.serial_listener != null) {
            self.serial = try self.accept_device(&self.serial_listener, deadline);
        }
    }

    /// Transfers ownership of the connected serial stream to the RPC client.
    pub fn take_serial(self: *Hosted) ?net.Stream {
        const stream = self.serial;
        self.serial = null;
        return stream;
    }

    fn accept_device(self: *Hosted, slot: *?net.Server, deadline: i64) !net.Stream {
        var listener = slot.*.?;
        slot.* = null;
        defer listener.deinit(self.io);

        var stream: ?net.Stream = null;
        errdefer if (stream) |accepted| accepted.close(self.io);
        try self.timed(deadline, error.HostedDeviceConnectTimeout, accept, .{ self.io, &listener, &stream });
        return stream.?;
    }

    fn accept(io: Io, listener: *net.Server, stream: *?net.Stream) anyerror!void {
        stream.* = try listener.accept(io);
    }

    pub fn finish(self: *Hosted) !void {
        try self.check(self.now());
        force_reap(self.io, &self.child);
    }

    pub fn check(self: *Hosted, _: i64) !void {
        if (self.child.id == null) {
            return error.HostedKernelExited;
        }

        const exited = try self.child_exited();
        if (exited) {
            const term = try self.child.wait(self.io);
            self.error_detail = std.fmt.bufPrint(&self.error_buffer, "{f}", .{term}) catch null;
            return error.HostedKernelExited;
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
        try self.send(input_record(.key, down, @bitCast(@as(u16, @backingInt(usage))), 0), deadline);
    }

    pub fn motion(self: *Hosted, delta: dsl.Delta, deadline: i64) !void {
        try self.send(input_record(.motion, false, @intCast(delta.x), @intCast(delta.y)), deadline);
    }

    pub fn button(self: *Hosted, name: dsl.Button, down: bool, deadline: i64) !void {
        const code: abi.MouseButton = switch (name) {
            .left => .left,
            .middle => .middle,
            .right => .right,
        };
        try self.send(input_record(.button, down, @bitCast(@as(u16, @backingInt(code))), 0), deadline);
    }

    pub fn wheel(self: *Hosted, delta: dsl.Delta, deadline: i64) !void {
        try self.send(input_record(.scroll, false, @intCast(delta.x), @intCast(delta.y)), deadline);
    }

    pub fn capture(self: *Hosted, allocator: std.mem.Allocator, deadline: i64) !image.Capture {
        const pixels = try allocator.alloc(u8, self.screen.size.pixel_count());
        errdefer allocator.free(pixels);

        while (self.now() < deadline) {
            try self.check(deadline);
            const ready = try self.screen.copy_frame(self.io, pixels);
            if (ready) {
                return .{
                    .frame = .{ .ashet = .{
                        .width = self.screen.size.width,
                        .height = self.screen.size.height,
                        .pixels = pixels,
                    } },
                    .storage = pixels,
                };
            }
            try self.pause_until(deadline);
        }

        return error.HostedScreenshotTimeout;
    }

    fn send(self: *Hosted, record: [8]u8, deadline: i64) !void {
        const input = self.input orelse return error.HostedInputUnavailable;
        try self.timed(deadline, error.HostedInputTimeout, write_record, .{ self.io, input, record });
    }

    fn write_record(io: Io, stream: net.Stream, record: [8]u8) anyerror!void {
        var writer = stream.writer(io, &.{});
        writer.interface.writeAll(&record) catch return writer.err.?;
    }

    fn timed(
        self: *Hosted,
        deadline: i64,
        timeout_error: anyerror,
        function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) !void {
        try self.check(deadline);
        if (self.now() >= deadline) return timeout_error;

        const Outcome = union(enum) {
            operation: anyerror!void,
            monitor: anyerror!void,
        };
        var results: [2]Outcome = undefined;
        var select: Io.Select(Outcome) = .init(self.io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.operation, function, args);
        try select.concurrent(.monitor, monitor, .{ self, deadline, timeout_error });
        switch (try select.await()) {
            .operation, .monitor => |result| try result,
        }
    }

    fn monitor(self: *Hosted, deadline: i64, timeout_error: anyerror) anyerror!void {
        while (self.now() < deadline) {
            try self.check(deadline);
            try self.pause_until(deadline);
        }
        return timeout_error;
    }

    fn pause_until(self: *Hosted, deadline: i64) !void {
        const remaining = deadline - self.now();
        if (remaining > 0) {
            try self.sleep(@min(poll_ms, remaining));
        }
    }

    fn child_exited(self: *Hosted) !bool {
        if (builtin.os.tag == .windows) {
            const windows = std.os.windows;
            const timeout: windows.LARGE_INTEGER = 0;
            return switch (windows.ntdll.NtWaitForSingleObject(self.child.id.?, .FALSE, &timeout)) {
                .WAIT_0 => true,
                .TIMEOUT => false,
                else => |status| windows.unexpectedStatus(status),
            };
        }
        if (builtin.os.tag != .linux) return error.UnsupportedHostedTarget;

        var fds = [_]linux.pollfd{.{ .fd = self.pidfd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&fds, fds.len, 0);
        return switch (linux.errno(ready)) {
            .SUCCESS => ready != 0,
            .INTR => false,
            else => |err| std.posix.unexpectedErrno(err),
        };
    }
};

const Screen = struct {
    size: config.ScreenSize,
    storage: []u8,
    mutex: Io.Mutex = .init,
    latest: ?usize = null,
    failure: ?anyerror = null,

    fn init(allocator: std.mem.Allocator, size: config.ScreenSize) !Screen {
        return .{ .size = size, .storage = try allocator.alloc(u8, 2 * size.pixel_count()) };
    }

    fn deinit(self: *Screen, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
    }

    fn frame(self: *Screen, index: usize) []u8 {
        const len = self.size.pixel_count();
        return self.storage[index * len ..][0..len];
    }

    fn read_frames(self: *Screen, io: Io, stream: net.Stream) void {
        var buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        var next: usize = 0;
        const failure = while (true) {
            const received = read_frame(&reader.interface, self.size, self.frame(next)) catch |err| break reader.err orelse err;
            if (!received)
                break error.HostedVideoClosed;

            self.mutex.lockUncancelable(io);
            self.latest = next;
            self.mutex.unlock(io);
            next ^= 1;
        };
        self.mutex.lockUncancelable(io);
        self.failure = failure;
        self.mutex.unlock(io);
    }

    fn copy_frame(self: *Screen, io: Io, pixels: []u8) !bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.failure) |err|
            return err;

        const index = self.latest orelse return false;
        @memcpy(pixels, self.frame(index));
        return true;
    }
};

pub fn input_record(kind: InputKind, down: bool, x: i16, y: i16) [8]u8 {
    var record: [8]u8 = .{ @backingInt(kind), @intFromBool(down), 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(i16, record[2..4], x, .little);
    std.mem.writeInt(i16, record[4..6], y, .little);
    return record;
}

/// False indicates EOF between frames. EOF inside a frame is an error.
pub fn read_frame(reader: *Io.Reader, size: config.ScreenSize, pixels: []u8) !bool {
    std.debug.assert(pixels.len == size.pixel_count());
    var header: [4]u8 = undefined;
    const len = try reader.readSliceShort(&header);
    if (len == 0) return false;
    if (len != header.len) return error.TruncatedHostedFrame;

    if (std.mem.readInt(u16, header[0..2], .little) != size.width or
        std.mem.readInt(u16, header[2..4], .little) != size.height)
    {
        return error.InvalidHostedFrameSize;
    }
    if (try reader.readSliceShort(pixels) != pixels.len) return error.TruncatedHostedFrame;
    return true;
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
