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

/// Holds a bounded downstream frame, including its header and CRC.
pub const Request_Frame = struct {
    buffer: [max_request_size]u8 = undefined,

    /// Returns storage for encoding the request payload directly in the frame.
    pub fn payload(frame: *Request_Frame) []u8 {
        return frame.buffer[Header.size..][0..downstream_limit];
    }

    /// Seals an encoded payload with its header and CRC.
    pub fn seal(frame: *Request_Frame, header: Header, payload_len: usize) []const u8 {
        std.debug.assert(payload_len <= downstream_limit);
        frame.buffer[0..Header.size].* = header.encode(@intCast(payload_len));
        const end = Header.size + payload_len;
        std.mem.writeInt(u32, frame.buffer[end..][0..4], CRC.hash(frame.buffer[0..end]), .little);
        return frame.buffer[0 .. end + 4];
    }
};

/// A receiver for frames that carry only byte-aligned data.
pub const Receiver = Aligned_Receiver(1);

/// A receiver with a frame base aligned for the ABI's inline slice inputs.
pub fn Aligned_Receiver(comptime alignment: usize) type {
    return struct {
        buffer: [max_request_size]u8 align(alignment) = undefined,
        len: usize = 0,
        expected: usize = 0,
        header: Header = undefined,

        /// Discards the partial frame and resumes scanning for the magic bytes.
        pub fn reset(self: *@This()) void {
            self.len = 0;
            self.expected = 0;
        }

        /// Returns the next writable frame bytes up to the next parsing decision.
        pub fn read_buffer(self: *@This()) []u8 {
            const end = if (self.len < magic.len)
                self.len + 1
            else if (self.len < Header.size)
                Header.size
            else
                self.expected;
            return self.buffer[self.len..end];
        }

        /// Commits a read and returns a verified frame backed by the receive buffer.
        pub fn received(self: *@This(), count: usize) ?Frame {
            std.debug.assert(count <= self.read_buffer().len);
            if (count == 0)
                return null;
            if (self.len < magic.len) {
                const byte = self.buffer[self.len];
                if (byte != magic[self.len]) {
                    self.len = @intFromBool(byte == magic[0]);
                    return null;
                }
            }
            self.len += count;

            if (self.len == Header.size and self.expected == 0) {
                const header, const payload_len = Header.decode(self.buffer[0..Header.size]) catch {
                    self.reset();
                    return null;
                };
                if (payload_len > downstream_limit or header == .@"return" or header == .completed) {
                    self.reset();
                    return null;
                }
                self.header = header;
                self.expected = Header.size + payload_len + 4;
            }

            if (self.len != self.expected)
                return null;
            const end = self.len - 4;
            self.reset();
            const checksum = std.mem.readInt(u32, self.buffer[end..][0..4], .little);
            if (CRC.hash(self.buffer[0..end]) != checksum)
                return null;
            return .{ .header = self.header, .payload = self.buffer[Header.size..end] };
        }
    };
}

pub const Slice = extern struct { address: u32, count: u32 };

const Slice_Kind = enum(u8) { reference = 0, literal = 1 };

/// An input byte string carried by reference or inline in the request payload.
pub const Byte_String = Inline_Slice([]const u8, false);

/// A top-level immutable syscall slice carried by reference or inline as ABI elements.
pub fn Inline_Slice(comptime Argument: type, comptime encode_elements: bool) type {
    const Slice_Type = if (@typeInfo(Argument) == .optional) std.meta.Child(Argument) else Argument;
    const pointer = @typeInfo(Slice_Type).pointer;
    const Element = pointer.child;
    const alignment = pointer.attrs.@"align" orelse @alignOf(Element);

    return union(Slice_Kind) {
        const Value = @This();

        /// Identifies this type as an aligned request field.
        pub const is_inline_slice = true;

        reference: Slice,
        literal: []align(1) const Element,

        fn encode(value: Value, output: *std.Io.Writer, frame_offset: usize) std.Io.Writer.Error!void {
            try output.writeByte(@backingInt(value));
            switch (value) {
                .reference => |slice| try put(output, slice),
                .literal => |items| {
                    const count = std.math.cast(u32, items.len) orelse return error.WriteFailed;
                    try output.writeInt(u32, count, .little);
                    try output.splatByteAll(0, inline_padding(frame_offset + 1 + @sizeOf(u32), alignment));
                    if (!encode_elements) {
                        try output.writeAll(items);
                    } else {
                        for (items) |item| {
                            try put(output, item);
                        }
                    }
                },
            }
        }

        fn decode(reader: *std.Io.Reader) !Value {
            const tag = std.enums.fromInt(Slice_Kind, try reader.takeByte()) orelse return error.BadPayload;
            if (tag == .reference)
                return .{ .reference = try get(reader, Slice) };

            const count = try reader.takeInt(u32, .little);
            const padding = try reader.take(inline_padding(Header.size + reader.seek, alignment));
            if (!std.mem.allEqual(u8, padding, 0))
                return error.BadPayload;
            const size = std.math.mul(usize, count, @sizeOf(Element)) catch return error.BadPayload;
            const bytes = try reader.take(size);
            if (!std.mem.isAligned(@intFromPtr(bytes.ptr), alignment))
                return error.BadPayload;

            if (Element != u8 and @sizeOf(Element) != 0) {
                var elements: std.Io.Reader = .fixed(bytes);
                for (0..count) |_| {
                    _ = try get(&elements, Element);
                }
                if (elements.seek != elements.end)
                    return error.BadPayload;
            }
            const items: [*]align(1) const Element = @ptrCast(bytes.ptr);
            return .{ .literal = items[0..count] };
        }

        /// Counts the inline bytes to retain for an ARC byte string.
        pub fn literal_len(value: Value) usize {
            return switch (value) {
                .reference => 0,
                .literal => |data| data.len,
            };
        }

        /// Copies an inline byte string into ARC-owned storage.
        pub fn retain(value: Value, tail: *[]u8) error{BadPayload}!Argument {
            switch (value) {
                .reference => return value.resolve(),
                .literal => |data| {
                    const owned = tail.*[0..data.len];
                    @memcpy(owned, data);
                    tail.* = tail.*[data.len..];
                    return owned;
                },
            }
        }

        /// Resolves the slice, borrowing the validated frame storage for an inline value.
        pub fn resolve(value: Value) error{BadPayload}!Argument {
            switch (value) {
                .reference => |slice| return to_abi(Argument, slice),
                .literal => |items| {
                    if (!std.mem.isAligned(@intFromPtr(items.ptr), alignment))
                        return error.BadPayload;
                    const aligned: Slice_Type = @alignCast(items);
                    return aligned;
                },
            }
        }
    };
}

/// Reports whether a request field uses the aligned inline slice encoding.
pub fn is_inline_slice(comptime T: type) bool {
    return @typeInfo(T) == .@"union" and @hasDecl(T, "is_inline_slice");
}

fn inline_padding(frame_offset: usize, alignment: usize) usize {
    return std.mem.alignForward(usize, frame_offset, alignment) - frame_offset;
}

/// Stores a native ARC and its inline bytes in one allocation.
pub fn ARC_Storage(comptime Native: type) type {
    return struct {
        const Storage = @This();

        native: Native,
        literal_len: usize,

        /// Allocates room for the ARC and the requested number of inline bytes.
        pub fn create(allocator: std.mem.Allocator, literal_len: usize) error{OutOfMemory}!*Storage {
            const memory = try allocator.alignedAlloc(u8, .of(Storage), @sizeOf(Storage) + literal_len);
            const storage: *Storage = @ptrCast(memory.ptr);
            storage.literal_len = literal_len;
            return storage;
        }

        /// Returns the writable tail used to retain inline bytes for this ARC.
        pub fn literals(storage: *Storage) []u8 {
            return storage.allocation()[@sizeOf(Storage)..];
        }

        /// Releases the ARC and all of its inline bytes together.
        pub fn destroy(allocator: std.mem.Allocator, native: *Native) void {
            const storage: *Storage = @alignCast(@fieldParentPtr("native", native));
            allocator.free(storage.allocation());
        }

        fn allocation(storage: *Storage) []align(@alignOf(Storage)) u8 {
            const ptr: [*]align(@alignOf(Storage)) u8 = @ptrCast(storage);
            return ptr[0 .. @sizeOf(Storage) + storage.literal_len];
        }
    };
}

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

/// Encodes a request into the frame payload, aligning inline slices from the frame start.
pub fn encode_request(payload: []u8, request: anytype) std.Io.Writer.Error!usize {
    var writer: std.Io.Writer = .fixed(payload);
    const fields = @typeInfo(@TypeOf(request)).@"struct";
    inline for (fields.field_names, fields.field_types) |field, T| {
        if (comptime is_inline_slice(T)) {
            try @field(request, field).encode(&writer, Header.size + writer.buffered().len);
        } else {
            try put(&writer, @field(request, field));
        }
    }
    return writer.buffered().len;
}

/// Writes response fields in declaration order.
pub fn put_fields(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    inline for (comptime std.meta.fieldNames(@TypeOf(value))) |field| {
        try put(writer, @field(value, field));
    }
}

/// Decodes one payload as consecutive struct fields and checks for trailing bytes.
pub fn decode_fields(payload: []const u8, comptime T: type) !T {
    var reader: std.Io.Reader = .fixed(payload);
    var result: T = undefined;
    const fields = @typeInfo(T).@"struct";
    inline for (fields.field_names, fields.field_types) |field, Field| {
        @field(result, field) = if (comptime is_inline_slice(Field))
            try Field.decode(&reader)
        else
            try get(&reader, Field);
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

test "byte string tags preserve binary data and ARC lifetime" {
    var payload: [17]u8 = undefined;
    const request: struct { path: Byte_String, data: Byte_String } = .{
        .path = .{ .reference = .{ .address = 0x1234, .count = 5 } },
        .data = .{ .literal = "a\x00b" },
    };
    const len = try encode_request(&payload, request);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0x34, 0x12, 0, 0, 5, 0, 0, 0, 1, 3, 0, 0, 0, 'a', 0, 'b' }, payload[0..len]);

    const decoded = try decode_fields(payload[0..len], @TypeOf(request));
    try std.testing.expectEqual(request.path.reference, decoded.path.reference);
    const Storage = ARC_Storage(u32);
    const storage = try Storage.create(std.testing.allocator, decoded.data.literal_len());
    defer Storage.destroy(std.testing.allocator, &storage.native);
    var tail = storage.literals();
    const data = try decoded.data.retain(&tail);
    @memset(&payload, 0);
    try std.testing.expectEqualStrings("a\x00b", data);

    try std.testing.expectError(error.BadPayload, decode_fields(&.{2}, struct { data: Byte_String }));
    try std.testing.expectError(error.EndOfStream, decode_fields(&.{ 1, 2, 0, 0, 0, 'a' }, struct { data: Byte_String }));
}

test "typed inline slices borrow aligned frame bytes" {
    const Request = struct {
        prefix: u8,
        first: Inline_Slice([]align(8) const u32, true),
        second: Inline_Slice(?[]align(8) const u64, true),
    };
    var buffer: [64]u8 = undefined;
    const len = try encode_request(&buffer, Request{
        .prefix = 0xa5,
        .first = .{ .literal = &.{ 0x11223344, 0x55667788 } },
        .second = .{ .literal = &.{0x9988776655443322} },
    });
    const payload = buffer[0..len];
    try std.testing.expectEqualSlices(u8, &.{
        0xa5, 1,    2,    0,    0,    0,    0,
        0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66,
        0x55, 1,    1,    0,    0,    0,    0,
        0,    0,    0x22, 0x33, 0x44, 0x55, 0x66,
        0x77, 0x88, 0x99,
    }, payload);

    var receiver: Aligned_Receiver(8) = .{};
    const frame = receiver.buffer[Header.size..][0..payload.len];
    @memcpy(frame, payload);
    const decoded = try decode_fields(frame, Request);
    const first = try decoded.first.resolve();
    const second = (try decoded.second.resolve()).?;
    try std.testing.expectEqual(@intFromPtr(&receiver.buffer[24]), @intFromPtr(first.ptr));
    try std.testing.expectEqual(@intFromPtr(&receiver.buffer[40]), @intFromPtr(second.ptr));

    const misaligned = receiver.buffer[Header.size + 1 ..][0..payload.len];
    @memcpy(misaligned, payload);
    try std.testing.expectError(error.BadPayload, decode_fields(misaligned, Request));

    @memcpy(frame, payload);
    frame[6] = 1;
    try std.testing.expectError(error.BadPayload, decode_fields(frame, Request));
    frame[6] = 0;
    try std.testing.expectError(error.EndOfStream, decode_fields(frame[0 .. frame.len - 1], Request));

    const absent: @FieldType(Request, "second") = .{ .reference = .{ .address = 0, .count = 0 } };
    try std.testing.expect((try absent.resolve()) == null);
}

test "receiver discards corrupt and oversized packets and accepts a fragmented 8 KiB payload" {
    const call: Header = .{ .call = .{ .id = 42, .syscall = @backingInt(Memory_Call.write) } };
    var receiver: Receiver = .{};
    const oversized = call.encode(downstream_limit + 1);
    try std.testing.expect(feed(&receiver, &oversized) == null);

    const small_header = call.encode(1);
    try std.testing.expect(feed(&receiver, &small_header) == null);
    // An all-zero trailer is invalid for this header and payload.
    try std.testing.expect(feed(&receiver, &.{ 0x55, 0, 0, 0, 0 }) == null);

    const header = call.encode(downstream_limit);
    const payload: [downstream_limit]u8 = @splat(0xB6);
    var crc = CRC.init();
    crc.update(&header);
    crc.update(&payload);
    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, crc.final(), .little);
    try std.testing.expect(feed(&receiver, "A") == null);
    try std.testing.expect(feed(&receiver, header[0..magic.len]) == null);
    try std.testing.expectEqual(Header.size - magic.len, receiver.read_buffer().len);
    try std.testing.expect(feed(&receiver, header[magic.len..]) == null);
    try std.testing.expectEqual(@as(usize, downstream_limit + 4), receiver.read_buffer().len);
    for (0..downstream_limit / 512) |index| {
        try std.testing.expect(feed(&receiver, payload[index * 512 ..][0..512]) == null);
    }
    try std.testing.expect(feed(&receiver, trailer[0..3]) == null);
    const frame = feed(&receiver, trailer[3..]) orelse return error.MissingFrame;
    try std.testing.expectEqual(@as(u32, 42), frame.header.call.id);
    try std.testing.expectEqualSlices(u8, &payload, frame.payload);
    try std.testing.expectEqual(@as(usize, 1), receiver.read_buffer().len);
}

fn feed(receiver: *Receiver, input: []const u8) ?Frame {
    var remaining = input;
    while (remaining.len != 0) {
        const window = receiver.read_buffer();
        const count = @min(window.len, remaining.len);
        @memcpy(window[0..count], remaining[0..count]);
        remaining = remaining[count..];
        if (receiver.received(count)) |frame| {
            std.debug.assert(remaining.len == 0);
            return frame;
        }
    }
    return null;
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
