//!
//! Small helper module for Zig std.Io.net.Stream as it fails to connect properly under a WINE environment
//! as wine does not support SO_REUSE_UNICASTPORT through AFD.
//!

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;

pub const Stream = if (builtin.os.tag == .windows) WindowsStream else NativeStream;

const NativeStream = struct {
    socket: net.Stream,

    pub fn connect(io: Io, endpoint: net.IpAddress) !NativeStream {
        return .{ .socket = try endpoint.connect(io, .{ .mode = .stream, .protocol = .tcp }) };
    }

    pub fn close(self: NativeStream, io: Io) void {
        self.socket.close(io);
    }

    pub fn read(self: NativeStream, io: Io, bytes: []u8) !usize {
        var buffers = [_][]u8{bytes};
        return self.socket.read(io, &buffers);
    }

    pub fn write_all(self: NativeStream, io: Io, bytes: []const u8) !void {
        var writer = self.socket.writer(io, &.{});
        writer.interface.writeAll(bytes) catch return writer.err.?;
    }
};

// Zig's Windows connect uses an AFD socket option that Wine rejects.
const WindowsStream = struct {
    const ws = std.os.windows.ws2_32;
    const Socket = usize;
    const invalid_socket = std.math.maxInt(Socket);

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
        extern "ws2_32" fn socket(family: c_int, socket_type: c_int, protocol: c_int) callconv(.winapi) Socket;
        extern "ws2_32" fn closesocket(socket: Socket) callconv(.winapi) c_int;
        extern "ws2_32" fn connect(socket: Socket, address: *const ws.sockaddr, length: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn recv(socket: Socket, data: [*]u8, length: c_int, flags: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn send(socket: Socket, data: [*]const u8, length: c_int, flags: c_int) callconv(.winapi) c_int;
    };

    socket: Socket,

    pub fn connect(_: Io, endpoint: net.IpAddress) !WindowsStream {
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
        if (result != 0) return socket_error("connect");
        return .{ .socket = socket };
    }

    pub fn close(self: WindowsStream, _: Io) void {
        _ = api.closesocket(self.socket);
        _ = api.WSACleanup();
    }

    pub fn read(self: WindowsStream, _: Io, bytes: []u8) !usize {
        const len = api.recv(self.socket, bytes.ptr, @intCast(bytes.len), 0);
        if (len < 0) return socket_error("recv");
        return @intCast(len);
    }

    pub fn write_all(self: WindowsStream, _: Io, bytes: []const u8) !void {
        var remaining = bytes;
        while (remaining.len != 0) {
            const len = api.send(self.socket, remaining.ptr, @intCast(remaining.len), 0);
            if (len <= 0) return socket_error("send");
            remaining = remaining[@intCast(len)..];
        }
    }

    fn socket_error(comptime operation: []const u8) error{WinsockError} {
        std.log.warn("Winsock " ++ operation ++ " failed with error {d}", .{api.WSAGetLastError()});
        return error.WinsockError;
    }
};
