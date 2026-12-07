const std = @import("std");
const Allocator = std.mem.Allocator;
const ParseOptions = std.json.ParseOptions;
const Scanner = std.json.Scanner;
const Stringify = std.json.Stringify;
const Value = std.json.Value;

pub const max_depth = 256;
pub const parse_options: ParseOptions = .{
    .allocate = .alloc_if_needed,
    .ignore_unknown_fields = true,
    .parse_numbers = false,
};
pub const ValidationError = error{InvalidArguments};

pub fn decode(comptime T: type, allocator: Allocator, raw: []const u8) std.json.ParseError(Scanner)!T {
    return std.json.parseFromSliceLeaky(T, allocator, raw, parse_options);
}

pub fn parseObject(comptime T: type, allocator: Allocator, source: *Scanner, options: ParseOptions) std.json.ParseError(Scanner)!T {
    if (try source.next() != .object_begin) return error.UnexpectedToken;

    const info = @typeInfo(T).@"struct";
    var seen: [info.field_names.len]bool = @splat(false);
    var result: T = undefined;
    while (true) {
        const key_token = try source.nextAlloc(allocator, .alloc_if_needed);
        const key = switch (key_token) {
            .object_end => break,
            .string, .allocated_string => |text| text,
            else => return error.UnexpectedToken,
        };
        defer if (key_token == .allocated_string) allocator.free(key_token.allocated_string);

        inline for (info.field_names, info.field_types, 0..) |name, Field, index| {
            if (std.mem.eql(u8, key, name)) {
                if (seen[index] and options.duplicate_field_behavior == .@"error") return error.DuplicateField;
                const value = try parseField(Field, allocator, source, options);
                if (!seen[index] or options.duplicate_field_behavior == .use_last) @field(result, name) = value;
                seen[index] = true;
                break;
            }
        } else {
            if (!options.ignore_unknown_fields) return error.UnknownField;
            try source.skipValue();
        }
    }

    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, Field, attrs, index| {
        if (!seen[index]) @field(result, name) = attrs.defaultValue(Field) orelse return error.MissingField;
    }
    return result;
}

fn parseField(comptime T: type, allocator: Allocator, source: *Scanner, options: ParseOptions) std.json.ParseError(Scanner)!T {
    switch (@typeInfo(T)) {
        // QAPI optionality means absence. An explicit JSON null belongs to the
        // field's type, for example StrOrNull or any.
        .optional => |optional| return try parseField(optional.child, allocator, source, options),
        .pointer => |ptr| if (ptr.size == .slice and ptr.child == u8) {
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        },
        .int, .float => if (try source.peekNextTokenType() != .number) return error.UnexpectedToken,
        .@"enum" => if (try source.peekNextTokenType() != .string) return error.UnexpectedToken,
        else => {},
    }
    return std.json.innerParse(T, allocator, source, options);
}

pub fn takeValue(source: *Scanner) Scanner.NextError![]const u8 {
    switch (try source.peekNextTokenType()) {
        .object_end, .array_end, .end_of_document => return error.SyntaxError,
        else => {},
    }
    const start = source.cursor;
    try source.skipValue();
    return source.input[start..source.cursor];
}

pub fn findMember(allocator: Allocator, raw: []const u8, name: []const u8) std.json.ParseError(Scanner)!?[]const u8 {
    var scanner = Scanner.initCompleteInput(allocator, raw);
    defer scanner.deinit();

    if (try scanner.next() != .object_begin) return error.UnexpectedToken;
    var result: ?[]const u8 = null;
    while (true) {
        const key = switch (try scanner.nextAlloc(allocator, .alloc_if_needed)) {
            .object_end => break,
            .string, .allocated_string => |text| text,
            else => return error.UnexpectedToken,
        };
        const value = try takeValue(&scanner);
        if (std.mem.eql(u8, key, name)) {
            if (result != null) return error.DuplicateField;
            result = value;
        }
    }
    return result;
}

fn writeFields(value: anytype, writer: *Stringify) Stringify.Error!void {
    const T = @TypeOf(value);
    if (T == void) return;

    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const field = @field(value, name);
        if (@typeInfo(@TypeOf(field)) != .optional or field != null) {
            try writer.objectField(name);
            try writer.write(field);
        }
    }
}

pub fn writeFlat(value: anytype, writer: *Stringify) Stringify.Error!void {
    try writer.beginObject();
    try writeFields(value.common, writer);
    try writer.objectField(@TypeOf(value).discriminator);
    try writer.write(std.meta.activeTag(value.variant));
    switch (value.variant) {
        inline else => |branch| try writeFields(if (@typeInfo(@TypeOf(branch)) == .pointer) branch.* else branch, writer),
    }
    try writer.endObject();
}

pub fn parseFlat(comptime T: type, allocator: Allocator, source: *Scanner) std.json.ParseError(Scanner)!T {
    const raw = try takeValue(source);
    const tag_raw = try findMember(allocator, raw, T.discriminator) orelse return error.MissingField;
    const tag = try decode(std.meta.Tag(T.Variant), allocator, tag_raw);
    const common = try decode(T.Common, allocator, raw);
    const variant: T.Variant = switch (tag) {
        inline else => |field| blk: {
            const field_type = @FieldType(T.Variant, @tagName(field));
            const value = if (field_type == void) {} else try decode(field_type, allocator, raw);
            break :blk @unionInit(T.Variant, @tagName(field), value);
        },
    };
    return .{ .common = common, .variant = variant };
}

pub fn writeAlternate(value: anytype, writer: *Stringify) Stringify.Error!void {
    switch (value) {
        inline else => |branch| try writer.write(branch),
    }
}

/// A byte list has a different wire representation from a QAPI string.
pub const ByteList = struct {
    items: []const u8,

    pub fn jsonStringify(self: ByteList, writer: *Stringify) Stringify.Error!void {
        try writer.beginArray();
        for (self.items) |byte| try writer.write(byte);
        try writer.endArray();
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: ParseOptions) std.json.ParseError(@TypeOf(source.*))!ByteList {
        if (try source.peekNextTokenType() != .array_begin) return error.UnexpectedToken;
        return .{ .items = try std.json.innerParse([]const u8, allocator, source, options) };
    }
};

pub const Property = struct {
    name: []const u8,
    value: Value,
};

pub fn writeDevice(value: anytype, writer: *Stringify) Stringify.Error!void {
    try writer.beginObject();
    inline for (.{ "driver", "bus", "id" }) |name| {
        const field = @field(value, name);
        if (@typeInfo(@TypeOf(field)) != .optional or field != null) {
            try writer.objectField(name);
            try writer.write(field);
        }
    }
    for (value.properties) |property| {
        try writer.objectField(property.name);
        try writer.write(property.value);
    }
    try writer.endObject();
}

pub fn validateDevice(value: anytype) ValidationError!void {
    try validate(value, 1);
    // Device-specific property lists are short. Check duplicates without a map.
    for (value.properties, 0..) |property, i| {
        if (std.mem.eql(u8, property.name, "driver") or
            std.mem.eql(u8, property.name, "bus") or
            std.mem.eql(u8, property.name, "id")) return error.InvalidArguments;
        for (value.properties[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, property.name)) return error.InvalidArguments;
        }
    }
}

pub fn validate(value: anytype, depth: usize) ValidationError!void {
    if (depth >= max_depth) return error.InvalidArguments;
    const T = @TypeOf(value);
    if (T == Value) return validateJson(value, depth);

    switch (@typeInfo(T)) {
        .float => if (!std.math.isFinite(value)) return error.InvalidArguments,
        .optional => if (value) |payload| try validate(payload, depth),
        .pointer => |pointer| switch (pointer.size) {
            .one => try validate(value.*, depth),
            .slice => if (pointer.child == u8) {
                if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidArguments;
            } else {
                for (value) |item| try validate(item, depth + 1);
            },
            else => unreachable,
        },
        .@"struct" => {
            if (T == ByteList) return;
            inline for (@typeInfo(T).@"struct".field_names) |name| {
                try validate(@field(value, name), depth + 1);
            }
        },
        .@"union" => switch (value) {
            inline else => |payload| try validate(payload, depth),
        },
        else => {},
    }
}

fn validateJson(value: Value, depth: usize) ValidationError!void {
    switch (value) {
        .array => |array| for (array.items) |item| try validate(item, depth + 1),
        .object => |object| for (object.keys(), object.values()) |key, item| {
            try validate(key, depth + 1);
            try validate(item, depth + 1);
        },
        .float => |number| try validate(number, depth),
        .string => |text| try validate(text, depth),
        .number_string => |text| {
            var empty: [0]u8 = .{};
            var scratch = std.heap.FixedBufferAllocator.init(&empty);
            var scanner = Scanner.initCompleteInput(scratch.allocator(), text);
            defer scanner.deinit();
            if ((scanner.peekNextTokenType() catch return error.InvalidArguments) != .number)
                return error.InvalidArguments;
            scanner.skipValue() catch return error.InvalidArguments;
            if ((scanner.next() catch return error.InvalidArguments) != .end_of_document)
                return error.InvalidArguments;
        },
        else => {},
    }
}

pub const Null = struct {
    pub fn jsonStringify(_: Null, writer: *Stringify) Stringify.Error!void {
        try writer.write(null);
    }

    pub fn jsonParse(_: Allocator, source: *Scanner, _: ParseOptions) std.json.ParseError(Scanner)!Null {
        if (try source.next() != .null) return error.UnexpectedToken;
        return .{};
    }
};
