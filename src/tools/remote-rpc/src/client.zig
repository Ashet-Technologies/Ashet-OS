const std = @import("std");
const serial = @import("serial");

pub const abi = @import("rpc-abi");
pub const wire = @import("wire");

pub const Connection = union(enum) {
    socket: std.Io.net.Stream,
    device: std.Io.File,

    /// Connects to a Unix socket carrying the RPC byte stream.
    pub fn connect_unix(io: std.Io, path: []const u8) !Connection {
        const address = try std.Io.net.UnixAddress.init(path);
        return .{ .socket = try address.connect(io) };
    }

    /// Opens a host serial device with the RPC UART settings.
    pub fn open_serial(io: std.Io, path: []const u8) !Connection {
        const port = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        errdefer port.close(io);
        try serial.configureSerialPort(port, .{ .baud_rate = 115_200 });
        try serial.flushSerialPort(port, .both);
        return .{ .device = port };
    }

    /// Closes the underlying socket or serial device.
    pub fn close(connection: Connection, io: std.Io) void {
        switch (connection) {
            .socket => |socket| socket.close(io),
            .device => |device| device.close(io),
        }
    }

    fn read(connection: Connection, io: std.Io, buffer: []u8) anyerror!usize {
        var buffers = [_][]u8{buffer};
        return switch (connection) {
            .socket => |socket| socket.read(io, &buffers),
            .device => |device| device.readStreaming(io, &buffers),
        };
    }

    fn write(connection: Connection, io: std.Io, bytes: []const u8) !void {
        switch (connection) {
            .socket => |socket| {
                var buffer: [1024]u8 = undefined;
                var writer = socket.writer(io, &buffer);
                try writer.interface.writeAll(bytes);
                try writer.interface.flush();
            },
            .device => |device| try device.writeStreamingAll(io, bytes),
        }
    }
};

/// Returns a type that holds a decoded result or a remote status.
pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        status: wire.Status,
    };
}

pub const Completion = struct {
    id: u32,
    status: wire.Status,
    payload: []u8,

    /// Decodes a completion using the generated bindings for its ARC type.
    pub fn decode(completion: Completion, comptime ARC: type) !Result(ARC.Response) {
        return if (completion.status == .success)
            .{ .ok = try ARC.decode(completion.payload) }
        else
            .{ .status = completion.status };
    }

    /// Frees the completion payload with the client allocator.
    pub fn deinit(completion: Completion, allocator: std.mem.Allocator) void {
        allocator.free(completion.payload);
    }
};

/// A single owner drives the connection. Request methods collect unsolicited
/// completions, and next_completion can also read them while the host is idle.
pub const Client = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    connection: Connection,
    progress_timeout_ms: i64 = 30_000,
    /// Optional absolute deadline on the host's awake clock, in milliseconds.
    deadline_ms: ?i64 = null,
    next_id: u32 = 1,
    completions: std.ArrayList(Completion) = .empty,
    rx: [8192]u8 = undefined,
    rx_start: usize = 0,
    rx_end: usize = 0,

    /// Closes the connection and frees queued completion payloads.
    pub fn deinit(client: *Client) void {
        for (client.completions.items) |completion| {
            completion.deinit(client.allocator);
        }
        client.completions.deinit(client.allocator);
        client.connection.close(client.io);
    }

    /// Invokes a syscall with a request carrying inline values or guest addresses.
    pub fn call(client: *Client, comptime Call: type, args: Call.Request) !Result(Call.Response) {
        const id = try client.send_call(Call.id, args);
        var response: std.Io.Writer.Allocating = .init(client.allocator);
        defer response.deinit();
        const status = try client.read_return(id, &response.writer, null);
        return if (status == .success)
            .{ .ok = try Call.decode(response.written()) }
        else
            .{ .status = status };
    }

    /// Sends an encoded syscall request and streams the reply to the writer.
    pub fn call_raw(client: *Client, syscall: u32, payload: []const u8, sink: *std.Io.Writer) !wire.Status {
        const id = client.new_id();
        try client.send(.{ .call = .{ .id = id, .syscall = syscall } }, payload);
        return client.read_return(id, sink, null);
    }

    /// Schedules a typed ARC and returns its request ID on acknowledgement.
    pub fn schedule(client: *Client, comptime ARC: type, inputs: ARC.Request) !Result(u32) {
        const id = client.new_id();
        try client.send_request(.{ .schedule = .{ .id = id, .arc_type = ARC.id } }, inputs);
        var sink: std.Io.Writer = .fixed(&.{});
        const status = try client.read_return(id, &sink, 0);
        return if (status == .success) .{ .ok = id } else .{ .status = status };
    }

    /// Requests cancellation of a previously acknowledged ARC.
    pub fn cancel(client: *Client, schedule_id: u32) !wire.Status {
        const id = client.new_id();
        try client.send(.{ .cancel = .{ .id = id, .schedule_id = schedule_id } }, &.{});
        var sink: std.Io.Writer = .fixed(&.{});
        return client.read_return(id, &sink, 0);
    }

    /// Returns the next queued or incoming ARC completion with an owned payload.
    pub fn next_completion(client: *Client) !Completion {
        if (client.take_queued_completion()) |completion|
            return completion;
        const header = try client.receive_header();
        if (header.header != .completed)
            return error.UnexpectedReturn;
        return client.read_completion(header);
    }

    /// Takes the oldest completion collected during a request without reading the transport.
    pub fn take_queued_completion(client: *Client) ?Completion {
        if (client.completions.items.len == 0)
            return null;
        return client.completions.orderedRemove(0);
    }

    /// Allocates aligned memory in the target process and returns its address.
    pub fn alloc(client: *Client, size: u32, alignment: u32) !Result(u32) {
        const id = try client.send_call(@backingInt(wire.Memory_Call.alloc), .{ .size = size, .alignment = alignment });
        var bytes: [4]u8 = undefined;
        var sink: std.Io.Writer = .fixed(&bytes);
        const status = try client.read_return(id, &sink, null);
        if (status != .success)
            return .{ .status = status };
        return .{ .ok = try wire.decode_value(sink.buffered(), u32) };
    }

    /// Frees a target allocation made by alloc.
    pub fn free(client: *Client, address: u32) !wire.Status {
        const id = try client.send_call(@backingInt(wire.Memory_Call.free), .{ .address = address });
        var sink: std.Io.Writer = .fixed(&.{});
        return client.read_return(id, &sink, 0);
    }

    /// Writes target memory in requests that fit the downstream payload limit.
    pub fn write(client: *Client, address: u32, bytes: []const u8) !wire.Status {
        if (@as(u64, address) + bytes.len > @as(u64, 1) << 32)
            return error.AddressOverflow;
        var frame: wire.Request_Frame = .{};
        const payload = frame.payload();
        var remaining = bytes;
        var offset: usize = 0;
        while (remaining.len != 0) {
            const len: usize = @min(remaining.len, payload.len - 4);
            std.mem.writeInt(u32, payload[0..4], address + @as(u32, @intCast(offset)), .little);
            @memcpy(payload[4..][0..len], remaining[0..len]);
            const id = client.new_id();
            try client.write_frame(frame.seal(.{ .call = .{ .id = id, .syscall = @backingInt(wire.Memory_Call.write) } }, 4 + len));
            var sink: std.Io.Writer = .fixed(&.{});
            const status = try client.read_return(id, &sink, 0);
            if (status != .success)
                return status;
            remaining = remaining[len..];
            offset += len;
        }
        return .success;
    }

    /// Streams a target address range to the writer and verifies the frame CRC.
    pub fn read(client: *Client, address: u32, count: u32, sink: *std.Io.Writer) !wire.Status {
        const id = try client.send_call(@backingInt(wire.Memory_Call.read), .{ .address = address, .count = count });
        return client.read_return(id, sink, count);
    }

    fn new_id(client: *Client) u32 {
        const id = client.next_id;
        client.next_id +%= 1;
        if (client.next_id == 0) {
            client.next_id = 1;
        }
        return id;
    }

    fn send(client: *Client, header: wire.Header, payload: []const u8) !void {
        if (payload.len > wire.downstream_limit)
            return error.PayloadTooLarge;
        var frame: wire.Request_Frame = .{};
        @memcpy(frame.payload()[0..payload.len], payload);
        try client.write_frame(frame.seal(header, payload.len));
    }

    fn send_request(client: *Client, header: wire.Header, request: anytype) !void {
        var frame: wire.Request_Frame = .{};
        const len = wire.encode_request(frame.payload(), request) catch return error.RequestTooLarge;
        try client.write_frame(frame.seal(header, len));
    }

    fn send_call(client: *Client, syscall: u32, request: anytype) !u32 {
        const id = client.new_id();
        try client.send_request(.{ .call = .{ .id = id, .syscall = syscall } }, request);
        return id;
    }

    fn write_frame(client: *Client, bytes: []const u8) !void {
        const timeout = try client.io_timeout();
        const Outcome = union(enum) {
            write: anyerror!void,
            timer: std.Io.Cancelable!void,
        };
        var results: [2]Outcome = undefined;
        var select: std.Io.Select(Outcome) = .init(client.io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.write, Connection.write, .{ client.connection, client.io, bytes });
        try select.concurrent(.timer, std.Io.sleep, .{ client.io, .fromMilliseconds(timeout), .awake });
        switch (try select.await()) {
            .write => |result| try result,
            .timer => |result| {
                try result;
                return error.Timeout;
            },
        }
    }

    fn io_timeout(client: *const Client) !i64 {
        const deadline = client.deadline_ms orelse return client.progress_timeout_ms;
        const remaining = deadline -| std.Io.Clock.awake.now(client.io).toMilliseconds();
        if (remaining <= 0)
            return error.Timeout;
        return @min(remaining, client.progress_timeout_ms);
    }

    fn read_return(client: *Client, id: u32, sink: *std.Io.Writer, expected_len: ?u32) !wire.Status {
        while (true) {
            const header = try client.receive_header();
            switch (header.header) {
                .@"return" => |reply| {
                    if (reply.id != id)
                        return error.UnexpectedReturn;
                    if (expected_len) |len| {
                        if (header.len != if (reply.status == .success) len else 0)
                            return error.UnexpectedPayloadLength;
                    }
                    try client.receive_payload(header, sink);
                    return reply.status;
                },
                .completed => {
                    const completion = try client.read_completion(header);
                    errdefer completion.deinit(client.allocator);
                    try client.completions.append(client.allocator, completion);
                },
                else => return error.UnexpectedFrame,
            }
        }
    }

    fn read_completion(client: *Client, header: Incoming) !Completion {
        var writer: std.Io.Writer.Allocating = .init(client.allocator);
        defer writer.deinit();
        try client.receive_payload(header, &writer.writer);
        return .{
            .id = header.header.completed.id,
            .status = header.header.completed.status,
            .payload = try writer.toOwnedSlice(),
        };
    }

    const Incoming = struct {
        header: wire.Header,
        len: u32,
        checksum: wire.CRC,
    };

    fn receive_header(client: *Client) !Incoming {
        var bytes: [wire.Header.size]u8 = undefined;
        var prefix: usize = 0;
        while (prefix < wire.magic.len) {
            var byte: [1]u8 = undefined;
            try client.read_all(&byte);
            prefix = if (byte[0] == wire.magic[prefix]) prefix + 1 else @intFromBool(byte[0] == wire.magic[0]);
        }
        bytes[0..wire.magic.len].* = wire.magic.*;
        try client.read_all(bytes[wire.magic.len..]);
        const header, const len = try wire.Header.decode(&bytes);
        var checksum = wire.CRC.init();
        checksum.update(&bytes);
        return .{ .header = header, .len = len, .checksum = checksum };
    }

    fn receive_payload(client: *Client, header: Incoming, sink: *std.Io.Writer) !void {
        var checksum = header.checksum;
        var remaining = header.len;
        var buffer: [8192]u8 = undefined;
        while (remaining != 0) {
            const chunk = buffer[0..@min(buffer.len, remaining)];
            try client.read_all(chunk);
            checksum.update(chunk);
            try sink.writeAll(chunk);
            remaining -= @intCast(chunk.len);
        }
        var trailer: [4]u8 = undefined;
        try client.read_all(&trailer);
        if (checksum.final() != std.mem.readInt(u32, &trailer, .little))
            return error.BadChecksum;
    }

    fn read_all(client: *Client, bytes: []u8) !void {
        var remaining = bytes;
        while (remaining.len != 0) {
            if (client.rx_start == client.rx_end) {
                try client.receive_chunk();
            }
            const count = @min(remaining.len, client.rx_end - client.rx_start);
            @memcpy(remaining[0..count], client.rx[client.rx_start..][0..count]);
            client.rx_start += count;
            remaining = remaining[count..];
        }
    }

    fn receive_chunk(client: *Client) !void {
        const timeout = try client.io_timeout();
        const Outcome = union(enum) {
            read: anyerror!usize,
            timer: std.Io.Cancelable!void,
        };
        var results: [2]Outcome = undefined;
        var select: std.Io.Select(Outcome) = .init(client.io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.read, Connection.read, .{ client.connection, client.io, &client.rx });
        try select.concurrent(.timer, std.Io.sleep, .{
            client.io, .fromMilliseconds(timeout), .awake,
        });
        switch (try select.await()) {
            .read => |result| {
                const count = try result;
                if (count == 0)
                    return error.EndOfStream;
                client.rx_start = 0;
                client.rx_end = count;
            },
            .timer => |result| {
                try result;
                return error.Timeout;
            },
        }
    }
};
