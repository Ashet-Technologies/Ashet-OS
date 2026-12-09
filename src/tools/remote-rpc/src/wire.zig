const std = @import("std");

pub const magic = "ARPC";
pub const prefix_size = 9;
pub const downstream_limit = 8 * 1024;
pub const max_request_size = Header.size + downstream_limit + 4;
pub const CRC = std.hash.Crc32;

/// Protocol statuses and numeric errors from the Ashet ABI.
pub const Status = enum(u32) {
    success = 0,
    bad_payload = 0x10000,
    unknown_syscall = 0x10001,
    unsupported = 0x10002,
    out_of_memory = 0x10003,
    invalid_allocation = 0x10004,
    unknown_arc = 0x10005,
    busy = 0x10006,
    unexpected_abi = 0x10007,
    _,

    /// Maps a protocol error to its wire status.
    pub fn from_error(err: error{
        BadPayload,
        UnknownSyscall,
        Unsupported,
        OutOfMemory,
        InvalidAllocation,
        UnknownArc,
        Busy,
        Unexpected,
    }) Status {
        return switch (err) {
            error.BadPayload => .bad_payload,
            error.UnknownSyscall => .unknown_syscall,
            error.Unsupported => .unsupported,
            error.OutOfMemory => .out_of_memory,
            error.InvalidAllocation => .invalid_allocation,
            error.UnknownArc => .unknown_arc,
            error.Busy => .busy,
            error.Unexpected => .unexpected_abi,
        };
    }
};

pub const Memory_Call = enum(u32) {
    alloc = 0xFFFF_FFFC,
    free = 0xFFFF_FFFD,
    write = 0xFFFF_FFFE,
    read = 0xFFFF_FFFF,
};

pub const Kind = enum(u8) {
    call = 1,
    @"return" = 2,
    schedule = 3,
    cancel = 4,
    completed = 5,

    /// Decodes a frame kind from the header byte.
    pub fn from_byte(byte: u8) error{BadFrame}!Kind {
        return std.enums.fromInt(Kind, byte) orelse error.BadFrame;
    }
};

pub const Header = union(Kind) {
    call: struct { id: u32, syscall: u32 },
    @"return": Result,
    schedule: struct { id: u32, arc_type: u32 },
    cancel: struct { id: u32, schedule_id: u32 },
    completed: Result,

    pub const Result = struct { id: u32, status: Status };

    pub const size = prefix_size + 8;

    /// Encodes the header and its payload length in wire byte order.
    pub fn encode(header: Header, payload_len: u32) [size]u8 {
        const id, const value = switch (header) {
            .call => |call| .{ call.id, call.syscall },
            .@"return", .completed => |result| .{ result.id, @backingInt(result.status) },
            .schedule => |arc| .{ arc.id, arc.arc_type },
            .cancel => |arc| .{ arc.id, arc.schedule_id },
        };
        var bytes: [size]u8 = undefined;
        bytes[0..4].* = magic.*;
        bytes[4] = @backingInt(header);
        std.mem.writeInt(u32, bytes[5..9], payload_len, .little);
        std.mem.writeInt(u32, bytes[9..13], id, .little);
        std.mem.writeInt(u32, bytes[13..17], value, .little);
        return bytes;
    }

    /// Validates and decodes the header and its payload length.
    pub fn decode(bytes: *const [size]u8) !struct { Header, u32 } {
        if (!std.mem.eql(u8, bytes[0..4], magic))
            return error.BadFrame;
        const id = std.mem.readInt(u32, bytes[9..13], .little);
        const value = std.mem.readInt(u32, bytes[13..17], .little);
        const header: Header = switch (try Kind.from_byte(bytes[4])) {
            .call => .{ .call = .{ .id = id, .syscall = value } },
            .@"return" => .{ .@"return" = .{ .id = id, .status = @fromBackingInt(value) } },
            .schedule => .{ .schedule = .{ .id = id, .arc_type = value } },
            .cancel => .{ .cancel = .{ .id = id, .schedule_id = value } },
            .completed => .{ .completed = .{ .id = id, .status = @fromBackingInt(value) } },
        };
        return .{ header, std.mem.readInt(u32, bytes[5..9], .little) };
    }
};

pub const Frame = struct { header: Header, payload: []const u8 };

pub const Receiver = struct {
    buffer: [max_request_size]u8 = undefined,
    len: usize = 0,
    expected: usize = 0,

    /// Discards the partial frame and resumes scanning for the magic bytes.
    pub fn reset(self: *Receiver) void {
        self.len = 0;
        self.expected = 0;
    }

    /// Reads can be batched until the next point where framing needs a decision.
    pub fn next_read_length(self: *const Receiver) usize {
        if (self.len < magic.len)
            return 1;
        if (self.len < Header.size)
            return Header.size - self.len;
        return self.expected - self.len;
    }

    /// Feeds one byte and returns a frame backed by the receiver buffer when its CRC passes.
    pub fn push(self: *Receiver, byte: u8) ?Frame {
        if (self.len < magic.len and byte != magic[self.len]) {
            self.reset();
            if (byte != magic[0])
                return null;
        }
        self.buffer[self.len] = byte;
        self.len += 1;

        if (self.len == Header.size) {
            const header, const payload_len = Header.decode(self.buffer[0..Header.size]) catch {
                self.reset();
                return null;
            };
            if (payload_len > downstream_limit or header == .@"return" or header == .completed) {
                self.reset();
                return null;
            }
            self.expected = Header.size + payload_len + 4;
        }

        if (self.len != self.expected)
            return null;
        const end = self.len - 4;
        self.reset();
        const checksum = std.mem.readInt(u32, self.buffer[end..][0..4], .little);
        if (CRC.hash(self.buffer[0..end]) != checksum)
            return null;
        const header, _ = Header.decode(self.buffer[0..Header.size]) catch unreachable;
        return .{ .header = header, .payload = self.buffer[Header.size..end] };
    }
};

pub const Slice = extern struct { address: u32, count: u32 };

/// Native ABI types use 32-bit addresses. The logical Zig slices use native
/// Zig layout, so project those to the same fixed-width pair on both sides.
pub fn Wire_Type(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |p| if (p.size == .slice) Slice else u32,
        .optional => |opt| Wire_Type(opt.child),
        else => T,
    };
}

/// Returns the successful result type of an ABI function.
pub fn Output_Type(comptime F: type) type {
    const R = @typeInfo(F).@"fn".return_type.?;
    return switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        .noreturn => void,
        else => R,
    };
}

/// Constructs an ABI address or handle from its 32-bit wire representation.
pub fn address(comptime T: type, bits: u32) T {
    return switch (@typeInfo(T)) {
        .pointer => @ptrFromInt(bits),
        .@"enum" => @fromBackingInt(@intCast(bits)),
        .int => @intCast(bits),
        else => @compileError("expected an ABI address"),
    };
}

/// Returns the 32-bit wire representation of an ABI address or handle.
pub fn address_bits(value: anytype) u32 {
    return switch (@typeInfo(@TypeOf(value))) {
        .pointer => @intCast(@intFromPtr(value)),
        .@"enum" => @intCast(@backingInt(value)),
        .int => @intCast(value),
        else => @compileError("expected an ABI address"),
    };
}

/// Converts a wire value to its ABI type and checks pointer alignment and slice bounds.
pub fn to_abi(comptime T: type, value: Wire_Type(T)) error{BadPayload}!T {
    switch (@typeInfo(T)) {
        .optional => |opt| {
            const bits = if (Wire_Type(opt.child) == Slice) value.address else value;
            if (bits == 0) {
                if (Wire_Type(opt.child) == Slice and value.count != 0)
                    return error.BadPayload;
                return null;
            }
            return try to_abi(opt.child, value);
        },
        .pointer => |p| {
            const bits = if (p.size == .slice) value.address else value;
            if (p.size == .slice and value.count == 0 and bits == 0)
                return &.{};
            const alignment = p.attrs.@"align" orelse switch (@typeInfo(p.child)) {
                .@"opaque", .@"fn" => 1,
                else => @alignOf(p.child),
            };
            if (bits == 0 or bits % alignment != 0)
                return error.BadPayload;
            if (p.size == .slice) {
                const end = @as(u64, bits) + @as(u64, value.count) * @sizeOf(p.child);
                if (end > @as(u64, 1) << 32)
                    return error.BadPayload;
                const ptr: [*]align(alignment) p.child = @ptrFromInt(bits);
                return ptr[0..value.count];
            }
            return @ptrFromInt(bits);
        },
        else => return value,
    }
}

/// Projects an ABI value into its wire representation.
pub fn from_abi(value: anytype) Wire_Type(@TypeOf(value)) {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .optional => if (value) |inner| from_abi(inner) else std.mem.zeroes(Wire_Type(T)),
        .pointer => |ptr| if (ptr.size == .slice)
            .{ .address = address_bits(value.ptr), .count = @intCast(value.len) }
        else
            address_bits(value),
        else => value,
    };
}

/// Writes one ABI value, preserving field offsets and clearing extern struct padding.
/// Untagged unions carry their native representation.
pub fn put(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try writer.writeByte(@intFromBool(value)),
        .pointer => try writer.writeInt(u32, address_bits(value), .little),
        .optional => try writer.writeInt(u32, if (value) |inner| address_bits(inner) else 0, .little),
        .@"enum" => try put(writer, @backingInt(value)),
        .@"struct" => |info| {
            if (info.layout != .@"extern")
                return writer.writeAll(std.mem.asBytes(&value));
            var bytes: [@sizeOf(T)]u8 = @splat(0);
            inline for (info.field_names) |name| {
                var field_writer: std.Io.Writer = .fixed(bytes[@offsetOf(T, name)..]);
                try put(&field_writer, @field(value, name));
            }
            try writer.writeAll(&bytes);
        },
        .array => {
            for (value) |item| {
                try put(writer, item);
            }
        },
        else => try writer.writeAll(std.mem.asBytes(&value)),
    }
}

/// Reads one value using its ABI representation.
pub fn get(reader: *std.Io.Reader, comptime T: type) !T {
    return switch (@typeInfo(T)) {
        .void => {},
        .bool => switch (try reader.takeByte()) {
            0 => false,
            1 => true,
            else => error.BadPayload,
        },
        .pointer => try to_abi(T, try reader.takeInt(u32, .little)),
        .optional => try to_abi(T, try reader.takeInt(u32, .little)),
        .@"enum" => |info| std.enums.fromInt(T, try get(reader, info.tag_type)) orelse error.BadPayload,
        .@"struct" => |info| blk: {
            if (info.layout != .@"extern") {
                break :blk try get_bytes(reader, T);
            }
            const bytes = try reader.take(@sizeOf(T));
            var result: T = undefined;
            inline for (info.field_names) |name| {
                var field_reader: std.Io.Reader = .fixed(bytes[@offsetOf(T, name)..]);
                @field(result, name) = try get(&field_reader, @FieldType(T, name));
            }
            break :blk result;
        },
        .array => blk: {
            var result: T = undefined;
            for (&result) |*item| {
                item.* = try get(reader, @TypeOf(item.*));
            }
            break :blk result;
        },
        else => try get_bytes(reader, T),
    };
}

fn get_bytes(reader: *std.Io.Reader, comptime T: type) !T {
    const bytes = try reader.takeArray(@sizeOf(T));
    return std.mem.bytesToValue(T, bytes);
}

comptime {
    if (@import("builtin").cpu.arch.endian() != .little) {
        @compileError("remote-rpc requires a little-endian host or target");
    }
}

/// Writes struct fields in declaration order without padding between them.
pub fn put_fields(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |field| {
        try put(writer, @field(value, field));
    }
}

/// Decodes one payload as consecutive struct fields and checks for trailing bytes.
pub fn decode_fields(payload: []const u8, comptime T: type) !T {
    var reader: std.Io.Reader = .fixed(payload);
    var result: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |field| {
        @field(result, field) = try get(&reader, @FieldType(T, field));
    }
    if (reader.seek != reader.end)
        return error.BadPayload;
    return result;
}

/// Decodes one value from a complete payload and checks for trailing bytes.
pub fn decode_value(payload: []const u8, comptime T: type) !T {
    var reader: std.Io.Reader = .fixed(payload);
    const value = try get(&reader, T);
    if (reader.seek != reader.end)
        return error.BadPayload;
    return value;
}

test "receiver discards corrupt and oversized packets and accepts a fragmented 8 KiB payload" {
    const call: Header = .{ .call = .{ .id = 42, .syscall = @backingInt(Memory_Call.write) } };
    var receiver: Receiver = .{};
    const oversized = call.encode(downstream_limit + 1);
    for (oversized) |byte| {
        try std.testing.expect(receiver.push(byte) == null);
    }

    const small_header = call.encode(1);
    for (small_header) |byte| {
        try std.testing.expect(receiver.push(byte) == null);
    }
    try std.testing.expect(receiver.push(0x55) == null);
    // An all-zero trailer is invalid for this header and payload.
    for (0..4) |_| {
        try std.testing.expect(receiver.push(0) == null);
    }

    const header = call.encode(downstream_limit);
    const payload: [downstream_limit]u8 = @splat(0xB6);
    var crc = CRC.init();
    crc.update(&header);
    crc.update(&payload);
    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, crc.final(), .little);
    try std.testing.expect(receiver.push('A') == null);
    for (header[0..magic.len]) |byte| {
        try std.testing.expectEqual(@as(usize, 1), receiver.next_read_length());
        try std.testing.expect(receiver.push(byte) == null);
    }
    try std.testing.expectEqual(Header.size - magic.len, receiver.next_read_length());
    for (header[magic.len..]) |byte| {
        try std.testing.expect(receiver.push(byte) == null);
    }
    try std.testing.expectEqual(@as(usize, downstream_limit + 4), receiver.next_read_length());
    for (payload) |byte| {
        try std.testing.expect(receiver.push(byte) == null);
    }
    for (trailer[0..3]) |byte| {
        try std.testing.expect(receiver.push(byte) == null);
    }
    const frame = receiver.push(trailer[3]) orelse return error.MissingFrame;
    try std.testing.expectEqual(@as(u32, 42), frame.header.call.id);
    try std.testing.expectEqualSlices(u8, &payload, frame.payload);
    try std.testing.expectEqual(@as(usize, 1), receiver.next_read_length());
}

test "responses carry status independently of the syscall header and accept u32 lengths" {
    const result: Header = .{ .completed = .{ .id = 17, .status = @fromBackingInt(123) } };
    const encoded = result.encode(std.math.maxInt(u32));
    const decoded, const len = try Header.decode(&encoded);
    try std.testing.expectEqual(result, decoded);
    try std.testing.expectEqual(@as(u32, 123), @backingInt(decoded.completed.status));
    try std.testing.expectEqual(@as(u32, 0x10003), @backingInt(Status.from_error(error.OutOfMemory)));
    try std.testing.expectEqual(std.math.maxInt(u32), len);
}
