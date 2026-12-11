//!
//! Small helper module for Zig std.Io.net.Stream as it fails to connect properly under a WINE environment
//! as wine does not support SO_REUSE_UNICASTPORT through AFD.
//!

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;

const Socket = if (builtin.os.tag == .windows)
    WindowsStream
else
    Linux_Stream;

/// A TCP stream owned by a hosted driver.
pub const Stream = struct {
    /// Selects blocking writes or nonblocking polling after connection setup.
    pub const Mode = enum { blocking, nonblocking };

    socket: ?Socket,
    io: Io,
    mode: Mode,

    /// Connects to the endpoint and configures the socket for the selected mode.
    pub fn connect(io: Io, endpoint: net.IpAddress, mode: Mode) !Stream {
        const socket = try Socket.connect(io, endpoint, mode);
        return .{ .socket = socket, .io = io, .mode = mode };
    }

    /// Returns whether the stream still owns an open socket.
    pub fn is_open(self: Stream) bool {
        return self.socket != null;
    }

    /// Closes the socket if it is still open.
    pub fn close(self: *Stream) void {
        const socket = self.socket orelse return;
        socket.close(self.io);
        self.socket = null;
    }

    /// Reads into a nonempty buffer. Returns zero when no data is available and StreamClosed at EOF.
    pub fn try_read(self: Stream, bytes: []u8) !usize {
        std.debug.assert(self.mode == .nonblocking);
        const socket = self.socket orelse return error.StreamClosed;
        return socket.try_read(bytes);
    }

    /// Writes available bytes without blocking or raising SIGPIPE.
    pub fn try_write(self: Stream, bytes: []const u8) !usize {
        std.debug.assert(self.mode == .nonblocking);
        return self.write(bytes);
    }

    /// Blocks until the entire buffer is sent or the socket fails.
    pub fn write_all(self: Stream, bytes: []const u8) !void {
        std.debug.assert(self.mode == .blocking);
        var remaining = bytes;
        while (remaining.len != 0) {
            const count = try self.write(remaining);
            if (count == 0)
                return error.SocketWriteFailed;
            remaining = remaining[count..];
        }
    }

    fn write(self: Stream, bytes: []const u8) !usize {
        const socket = self.socket orelse return error.SocketClosed;
        return socket.write(bytes, self.mode);
    }
};

const Linux_Stream = struct {
    const linux = std.os.linux;

    stream: net.Stream,

    fn connect(io: Io, endpoint: net.IpAddress, _: Stream.Mode) !Linux_Stream {
        return .{ .stream = try endpoint.connect(io, .{ .mode = .stream, .protocol = .tcp }) };
    }

    fn close(self: Linux_Stream, io: Io) void {
        self.stream.close(io);
    }

    fn try_read(self: Linux_Stream, bytes: []u8) !usize {
        const result = linux.recvfrom(self.stream.socket.handle, bytes.ptr, bytes.len, linux.MSG.DONTWAIT, null, null);
        return switch (linux.errno(result)) {
            .SUCCESS => if (result == 0) error.StreamClosed else result,
            .AGAIN, .INTR => 0,
            else => error.SocketReadFailed,
        };
    }

    fn write(self: Linux_Stream, bytes: []const u8, mode: Stream.Mode) !usize {
        const flags: u32 = if (mode == .nonblocking) linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT else linux.MSG.NOSIGNAL;
        while (true) {
            const result = linux.sendto(self.stream.socket.handle, bytes.ptr, bytes.len, flags, null, 0);
            switch (linux.errno(result)) {
                .SUCCESS => return result,
                .AGAIN => return 0,
                .INTR => {
                    if (mode == .nonblocking)
                        return 0;
                },
                else => return error.SocketWriteFailed,
            }
        }
    }
};

// Zig's Windows connect uses an AFD socket option that Wine rejects.
const WindowsStream = struct {
    const ws = std.os.windows.ws2_32;
    const Socket_Handle = usize;
    const invalid_socket = std.math.maxInt(Socket_Handle);
    const fionbio: c_ulong = 0x8004667e;
    const wsa_would_block = 10035;

    const WsaData = if (@sizeOf(usize) == 4) extern struct {
        version: u16,
        high_version: u16,
        description: [257]u8,
        system_status: [129]u8,
        max_sockets: u16,
        max_udp_datagram: u16,
        vendor_info: ?[*]u8,
    } else extern struct {
        version: u16,
        high_version: u16,
        max_sockets: u16,
        max_udp_datagram: u16,
        vendor_info: ?[*]u8,
        description: [257]u8,
        system_status: [129]u8,
    };

    const api = struct {
        extern "ws2_32" fn WSAStartup(version: u16, data: *WsaData) callconv(.winapi) c_int;
        extern "ws2_32" fn WSACleanup() callconv(.winapi) c_int;
        extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
        extern "ws2_32" fn socket(family: c_int, socket_type: c_int, protocol: c_int) callconv(.winapi) Socket_Handle;
        extern "ws2_32" fn closesocket(socket: Socket_Handle) callconv(.winapi) c_int;
        extern "ws2_32" fn connect(socket: Socket_Handle, address: *const ws.sockaddr, length: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn ioctlsocket(socket: Socket_Handle, command: c_ulong, value: *c_ulong) callconv(.winapi) c_int;
        extern "ws2_32" fn recv(socket: Socket_Handle, data: [*]u8, length: c_int, flags: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn send(socket: Socket_Handle, data: [*]const u8, length: c_int, flags: c_int) callconv(.winapi) c_int;
    };

    socket: Socket_Handle,

    fn connect(_: Io, endpoint: net.IpAddress, mode: Stream.Mode) !WindowsStream {
        var data: WsaData = undefined;
        const startup = api.WSAStartup(0x0202, &data);
        if (startup != 0) {
            std.log.err("WSAStartup failed with error {d}", .{startup});
            return error.WinsockStartupFailed;
        }
        errdefer _ = api.WSACleanup();

        const family: c_int = switch (endpoint) {
            .ip4 => ws.AF.INET,
            .ip6 => ws.AF.INET6,
        };
        const socket = api.socket(family, ws.SOCK.STREAM, ws.IPPROTO.TCP);
        if (socket == invalid_socket) return socket_error("socket");
        errdefer _ = api.closesocket(socket);

        const result = switch (endpoint) {
            .ip4 => |ip| blk: {
                const address: ws.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, ip.port), .addr = @bitCast(ip.bytes) };
                break :blk api.connect(socket, @ptrCast(&address), @sizeOf(ws.sockaddr.in));
            },
            .ip6 => |ip| blk: {
                const address: ws.sockaddr.in6 = .{
                    .port = std.mem.nativeToBig(u16, ip.port),
                    .flowinfo = ip.flow,
                    .addr = ip.bytes,
                    .scope_id = ip.interface.index,
                };
                break :blk api.connect(socket, @ptrCast(&address), @sizeOf(ws.sockaddr.in6));
            },
        };
        if (result != 0)
            return socket_error("connect");
        if (mode == .nonblocking) {
            var enabled: c_ulong = 1;
            if (api.ioctlsocket(socket, fionbio, &enabled) != 0)
                return socket_error("ioctlsocket");
        }
        return .{ .socket = socket };
    }

    fn close(self: WindowsStream, _: Io) void {
        _ = api.closesocket(self.socket);
        _ = api.WSACleanup();
    }

    fn try_read(self: WindowsStream, bytes: []u8) !usize {
        const len = api.recv(self.socket, bytes.ptr, @intCast(@min(bytes.len, std.math.maxInt(c_int))), 0);
        if (len > 0)
            return @intCast(len);
        if (len == 0)
            return error.StreamClosed;
        if (api.WSAGetLastError() == wsa_would_block)
            return 0;
        return socket_error("recv");
    }

    fn write(self: WindowsStream, bytes: []const u8, _: Stream.Mode) !usize {
        const len = api.send(self.socket, bytes.ptr, @intCast(@min(bytes.len, std.math.maxInt(c_int))), 0);
        if (len > 0)
            return @intCast(len);
        if (len < 0 and api.WSAGetLastError() == wsa_would_block)
            return 0;
        return socket_error("send");
    }

    fn socket_error(comptime operation: []const u8) error{WinsockError} {
        std.log.warn("Winsock " ++ operation ++ " failed with error {d}", .{api.WSAGetLastError()});
        return error.WinsockError;
    }
};
