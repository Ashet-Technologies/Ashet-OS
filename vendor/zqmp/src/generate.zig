const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const Writer = std.Io.Writer;

const Kind = enum {
    enumeration,
    structure,
    flat_union,
    alternate,
    command,
    event,
};

const Definition = struct {
    name: []const u8,
    kind: Kind,
    object: Object,
    path: []const u8,
    line: u64,
};

const Schema = struct {
    allocator: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    files: std.StringHashMapUnmanaged(void) = .empty,
    definitions: std.StringArrayHashMapUnmanaged(Definition) = .empty,
    visited: std.StringHashMapUnmanaged(void) = .empty,

    fn load(self: *Schema, path: []const u8) anyerror!void {
        const file = try self.files.getOrPut(self.allocator, path);
        if (file.found_existing) return;
        file.value_ptr.* = {};

        errdefer std.log.err("reading QAPI schema {s}", .{path});
        const source = try self.dir.readFileAlloc(self.io, path, self.allocator, .unlimited);
        const normalized = try normalize(self.allocator, source);
        var scanner = std.json.Scanner.initCompleteInput(self.allocator, normalized);
        defer scanner.deinit();
        var diagnostics: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&diagnostics);
        if (try scanner.next() != .array_begin) return error.InvalidDefinition;
        while (try scanner.peekNextTokenType() != .array_end) {
            const line = diagnostics.getLine();
            errdefer std.log.err("invalid QAPI entry at {s}:{d}", .{ path, line });
            const entry = try std.json.innerParse(Value, self.allocator, &scanner, .{ .max_value_len = normalized.len });
            const object = try asObject(entry);
            if (object.get("include")) |include| {
                const relative = try asString(include);
                if (std.fs.path.isAbsolute(relative)) return error.InvalidInclude;
                const resolved = try std.fs.path.resolveAlloc(self.allocator, &.{
                    std.fs.path.dirname(path) orelse ".", relative,
                });
                try self.load(resolved);
            } else if (object.get("pragma")) |pragma| {
                _ = try asObject(pragma);
            } else {
                try self.addDefinition(path, line, object);
            }
        }
        _ = try scanner.next();
        if (try scanner.next() != .end_of_document) return error.InvalidDefinition;
    }

    fn addDefinition(self: *Schema, path: []const u8, line: u64, object: Object) !void {
        const kinds = .{
            .{ "enum", Kind.enumeration },
            .{ "struct", Kind.structure },
            .{ "union", Kind.flat_union },
            .{ "alternate", Kind.alternate },
            .{ "command", Kind.command },
            .{ "event", Kind.event },
        };
        inline for (kinds) |entry| {
            if (object.get(entry[0])) |value| {
                const name = try asString(value);
                const definition = try self.definitions.getOrPut(self.allocator, name);
                if (definition.found_existing) {
                    std.log.err("duplicate QAPI definition {s}", .{name});
                    return error.DuplicateDefinition;
                }
                definition.value_ptr.* = .{ .name = name, .kind = entry[1], .path = path, .line = line, .object = object };
                return;
            }
        }
        return error.UnsupportedDefinition;
    }

    fn emit(self: *Schema, writer: *Writer) !void {
        try writer.writeAll(
            \\// Generated from QEMU 11.1.3 qapi/qapi-schema.json.
            \\const std = @import("std");
            \\const codec = @import("codec");
            \\pub const Property = codec.Property;
            \\pub const ByteList = codec.ByteList;
            \\pub const types = struct {
            \\
        );
        for (self.definitions.values()) |definition| {
            errdefer std.log.err("generating QAPI type {s} from {s}:{d}", .{ definition.name, definition.path, definition.line });
            try self.emitType(writer, definition);
        }
        try writer.writeAll("};\n");
        try self.emitCatalog(writer, .command, "Command");
        try self.emitCatalog(writer, .event, "EventKind");
        try self.emitMapping(writer, .command, "Args", "data", "Command");
        try self.emitMapping(writer, .command, "Result", "returns", "Command");
        try self.emitMapping(writer, .event, "EventData", "data", "EventKind");
        try writer.writeAll("pub const Success = union(Command) {\n");
        for (self.definitions.values()) |definition| {
            if (definition.kind != .command) continue;
            try writer.print("    @\"{s}\": Result(.@\"{s}\"),\n", .{ definition.name, definition.name });
        }
        try writer.writeAll(
            \\};
            \\pub const UnknownEvent = struct {
            \\    name: []const u8,
            \\    data_json: ?[]const u8,
            \\};
            \\pub const EventDataUnion = union(enum) {
            \\    unknown: UnknownEvent,
            \\
        );
        for (self.definitions.values()) |definition| {
            if (definition.kind != .event) continue;
            try writer.print("    @\"{s}\": EventData(.@\"{s}\"),\n", .{ definition.name, definition.name });
        }
        try writer.writeAll("};\n");
    }

    fn emitCatalog(self: *Schema, writer: *Writer, kind: Kind, name: []const u8) !void {
        try writer.print("pub const {s} = enum {{\n", .{name});
        for (self.definitions.values()) |definition| {
            if (definition.kind == kind) try writer.print("    @\"{s}\",\n", .{definition.name});
        }
        try writer.writeAll("};\n");
    }

    fn emitMapping(self: *Schema, writer: *Writer, kind: Kind, name: []const u8, key: []const u8, tag: []const u8) !void {
        try writer.print("pub fn {s}(comptime tag: {s}) type {{\n    return switch (tag) {{\n", .{ name, tag });
        for (self.definitions.values()) |definition| {
            if (definition.kind != kind) continue;
            errdefer std.log.err("generating QAPI payload for {s} from {s}:{d}", .{ definition.name, definition.path, definition.line });
            try writer.print("        .@\"{s}\" => ", .{definition.name});
            if (definition.object.get(key)) |data| {
                if (data == .object) {
                    try writer.writeAll("struct {\n");
                    try self.emitFields(writer, definition, data, null);
                    if (std.mem.eql(u8, definition.name, "device_add")) {
                        try writer.writeAll(
                            \\    properties: []const codec.Property = &.{},
                            \\    pub fn jsonStringify(value: @This(), out: *std.json.Stringify) std.json.Stringify.Error!void {
                            \\        try codec.writeDevice(value, out);
                            \\    }
                            \\
                        );
                    }
                    try emitObjectParser(writer);
                    try writer.writeAll("}");
                } else {
                    try self.writeType(writer, data, null);
                }
            } else {
                try writer.writeAll("struct {}");
            }
            try writer.writeAll(",\n");
        }
        try writer.writeAll("    };\n}\n");
    }

    fn emitType(self: *Schema, writer: *Writer, definition: Definition) !void {
        const object = definition.object;
        switch (definition.kind) {
            .command, .event => {},
            .enumeration => {
                try writer.print("pub const @\"{s}\" = enum {{\n", .{definition.name});
                for (try asArray(try required(object, "data"))) |member| {
                    try writer.print("    @\"{s}\",\n", .{try enumName(member)});
                }
                try writer.writeAll("};\n");
            },
            .structure => {
                try writer.print("pub const @\"{s}\" = struct {{\n", .{definition.name});
                try self.emitFields(writer, definition, .{ .string = definition.name }, null);
                try emitObjectParser(writer);
                try writer.writeAll("};\n");
            },
            .flat_union => try self.emitFlat(writer, definition),
            .alternate => try self.emitAlternate(writer, definition),
        }
    }

    fn emitFields(self: *Schema, writer: *Writer, definition: Definition, fields: Value, skip: ?[]const u8) anyerror!void {
        switch (fields) {
            .string => |name| {
                const base = self.definitions.get(name) orelse return error.UnknownType;
                if (base.kind != .structure) return error.InvalidBase;
                if (base.object.get("base")) |parent| try self.emitFields(writer, definition, parent, skip);
                try self.emitFields(writer, definition, try required(base.object, "data"), skip);
            },
            .object => |members| {
                for (members.keys(), members.values()) |key, member| {
                    const name = memberName(key);
                    if (skip) |ignored| {
                        if (std.mem.eql(u8, name, ignored)) continue;
                    }
                    const optional = key[0] == '*' or (member == .object and member.object.contains("if"));
                    try writer.print("    @\"{s}\": {s}", .{ name, if (optional) "?" else "" });
                    try self.writeType(writer, try memberType(member), definition.name);
                    if (optional) try writer.writeAll(" = null");
                    try writer.writeAll(",\n");
                }
            },
            else => return error.InvalidMembers,
        }
    }

    fn lookupField(self: *Schema, fields: Value, name: []const u8) anyerror!?Value {
        switch (fields) {
            .string => |ref| {
                const definition = self.definitions.get(ref) orelse return error.UnknownType;
                if (definition.kind != .structure) return error.InvalidBase;
                if (try self.lookupField(try required(definition.object, "data"), name)) |field| return field;
                if (definition.object.get("base")) |base| return self.lookupField(base, name);
                return null;
            },
            .object => |members| return members.get(name),
            else => return error.InvalidMembers,
        }
    }

    fn emitFlat(self: *Schema, writer: *Writer, definition: Definition) !void {
        const object = definition.object;
        const base = try required(object, "base");
        const discriminator = try asString(try required(object, "discriminator"));
        const tag_type = try asString(try memberType((try self.lookupField(base, discriminator)) orelse return error.UnknownDiscriminator));
        const tag = self.definitions.get(tag_type) orelse return error.UnknownType;
        if (tag.kind != .enumeration) return error.InvalidDiscriminator;
        const branches = try asObject(try required(object, "data"));

        try writer.print(
            \\pub const @"{s}" = struct {{
            \\    pub const discriminator = "{s}";
            \\    common: Common,
            \\    variant: Variant,
            \\    pub const Common = struct {{
            \\
        , .{ definition.name, discriminator });
        try self.emitFields(writer, definition, base, discriminator);
        try emitObjectParser(writer);
        try writer.print("    }};\n    pub const Variant = union(types.@\"{s}\") {{\n", .{tag_type});
        for (try asArray(try required(tag.object, "data"))) |member| {
            const name = try enumName(member);
            try writer.print("        @\"{s}\": ", .{name});
            if (branches.get(name)) |branch| {
                try self.writeType(writer, try memberType(branch), definition.name);
            } else {
                try writer.writeAll("void");
            }
            try writer.writeAll(",\n");
        }
        try writer.writeAll(
            \\    };
            \\    pub fn jsonStringify(value: @This(), out: *std.json.Stringify) std.json.Stringify.Error!void {
            \\        try codec.writeFlat(value, out);
            \\    }
            \\    pub fn jsonParse(allocator: std.mem.Allocator, source: *std.json.Scanner, _: std.json.ParseOptions) std.json.ParseError(std.json.Scanner)!@This() {
            \\        return codec.parseFlat(@This(), allocator, source);
            \\    }
            \\};
            \\
        );
    }

    fn emitAlternate(self: *Schema, writer: *Writer, definition: Definition) !void {
        const branches = try asObject(try required(definition.object, "data"));
        try writer.print("pub const @\"{s}\" = union(enum) {{\n", .{definition.name});
        for (branches.keys(), branches.values()) |name, member| {
            try writer.print("    @\"{s}\": ", .{name});
            try self.writeType(writer, try memberType(member), definition.name);
            try writer.writeAll(",\n");
        }
        try writer.writeAll(
            \\    pub fn jsonStringify(value: @This(), out: *std.json.Stringify) std.json.Stringify.Error!void {
            \\        try codec.writeAlternate(value, out);
            \\    }
            \\    pub fn jsonParse(allocator: std.mem.Allocator, source: *std.json.Scanner, options: std.json.ParseOptions) std.json.ParseError(std.json.Scanner)!@This() {
            \\        return switch (try source.peekNextTokenType()) {
            \\
        );
        for (branches.keys(), branches.values()) |name, member| {
            const expr = try memberType(member);
            const tokens = try self.jsonTokens(expr);
            try writer.print("            {s} => .{{ .@\"{s}\" = try std.json.innerParse(", .{ tokens, name });
            try self.writeType(writer, expr, definition.name);
            try writer.writeAll(", allocator, source, options) },\n");
        }
        try writer.writeAll(
            \\            else => error.UnexpectedToken,
            \\        };
            \\    }
            \\};
            \\
        );
    }

    fn jsonTokens(self: *Schema, expr: Value) ![]const u8 {
        if (expr == .array) return ".array_begin";
        const name = try asString(expr);
        if (builtin(name)) |item| return item.tokens;
        const definition = self.definitions.get(name) orelse return error.UnknownType;
        return switch (definition.kind) {
            .enumeration => ".string",
            .structure, .flat_union => ".object_begin",
            else => error.InvalidAlternate,
        };
    }

    fn writeType(self: *Schema, writer: *Writer, expr: Value, owner: ?[]const u8) anyerror!void {
        if (expr == .array) {
            if (expr.array.items.len != 1) return error.InvalidList;
            const element = try asString(expr.array.items[0]);
            if (std.mem.eql(u8, element, "uint8")) return writer.writeAll("codec.ByteList");
            try writer.writeAll("[]const ");
            return self.writeType(writer, expr.array.items[0], null);
        }
        const name = try asString(expr);
        if (builtin(name)) |item| return writer.writeAll(item.zig);
        const definition = self.definitions.get(name) orelse {
            std.log.err("unresolved QAPI type {s}", .{name});
            return error.UnknownType;
        };
        if (owner) |target| {
            self.visited.clearRetainingCapacity();
            if (try self.reaches(definition, target)) try writer.writeAll("*const ");
        }
        try writer.print("types.@\"{s}\"", .{name});
    }

    /// Lists already provide indirection. Find cycles formed by inline members.
    fn reaches(self: *Schema, definition: Definition, target: []const u8) anyerror!bool {
        if (std.mem.eql(u8, definition.name, target)) return true;
        if (definition.kind == .enumeration) return false;
        const visited = try self.visited.getOrPut(self.allocator, definition.name);
        if (visited.found_existing) return false;
        visited.value_ptr.* = {};

        if (definition.object.get("base")) |base| {
            if (base == .object) {
                if (try self.membersReach(base.object, target)) return true;
            } else if (try self.typeReaches(base, target)) return true;
        }
        if (definition.object.get("data")) |data| {
            if (data == .object and try self.membersReach(data.object, target)) return true;
        }
        return false;
    }

    fn membersReach(self: *Schema, members: Object, target: []const u8) !bool {
        for (members.values()) |member| {
            if (try self.typeReaches(try memberType(member), target)) return true;
        }
        return false;
    }

    fn typeReaches(self: *Schema, expr: Value, target: []const u8) !bool {
        if (expr == .array) return false;
        const name = try asString(expr);
        if (builtin(name) != null) return false;
        const definition = self.definitions.get(name) orelse return error.UnknownType;
        return self.reaches(definition, target);
    }
};

fn emitObjectParser(writer: *Writer) Writer.Error!void {
    try writer.writeAll(
        \\    pub fn jsonParse(allocator: std.mem.Allocator, source: *std.json.Scanner, options: std.json.ParseOptions) std.json.ParseError(std.json.Scanner)!@This() {
        \\        return codec.parseObject(@This(), allocator, source, options);
        \\    }
        \\
    );
}

const Builtin = struct { name: []const u8, zig: []const u8, tokens: []const u8 };

fn builtin(name: []const u8) ?Builtin {
    const builtins = [_]Builtin{
        .{ .name = "str", .zig = "[]const u8", .tokens = ".string" },
        .{ .name = "bool", .zig = "bool", .tokens = ".true, .false" },
        .{ .name = "int", .zig = "i64", .tokens = ".number" },
        .{ .name = "int8", .zig = "i8", .tokens = ".number" },
        .{ .name = "int16", .zig = "i16", .tokens = ".number" },
        .{ .name = "int32", .zig = "i32", .tokens = ".number" },
        .{ .name = "int64", .zig = "i64", .tokens = ".number" },
        .{ .name = "uint8", .zig = "u8", .tokens = ".number" },
        .{ .name = "uint16", .zig = "u16", .tokens = ".number" },
        .{ .name = "uint32", .zig = "u32", .tokens = ".number" },
        .{ .name = "uint64", .zig = "u64", .tokens = ".number" },
        .{ .name = "size", .zig = "u64", .tokens = ".number" },
        .{ .name = "number", .zig = "f64", .tokens = ".number" },
        .{ .name = "any", .zig = "std.json.Value", .tokens = "" },
        .{ .name = "null", .zig = "codec.Null", .tokens = ".null" },
    };
    for (builtins) |item| {
        if (std.mem.eql(u8, name, item.name)) return item;
    }
    return null;
}

fn memberName(name: []const u8) []const u8 {
    return if (name[0] == '*') name[1..] else name;
}

fn memberType(value: Value) !Value {
    return if (value == .object) required(value.object, "type") else value;
}

fn enumName(value: Value) ![]const u8 {
    return asString(if (value == .object) try required(value.object, "name") else value);
}

fn asObject(value: Value) !Object {
    return if (value == .object) value.object else error.ExpectedObject;
}

fn asString(value: Value) ![]const u8 {
    return if (value == .string) value.string else error.ExpectedString;
}

fn asArray(value: Value) ![]const Value {
    return if (value == .array) value.array.items else error.ExpectedArray;
}

fn required(object: Object, name: []const u8) !Value {
    return object.get(name) orelse {
        std.log.err("missing QAPI member {s}", .{name});
        return error.MissingMember;
    };
}

/// Convert the pinned QAPI dialect to standard JSON. std.json validates the
/// resulting containers, separators, and literal values.
fn normalize(allocator: Allocator, source: []const u8) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    const writer = &output.writer;

    try writer.writeByte('[');
    var depth: usize = 0;
    var have_definition = false;
    var index: usize = 0;
    while (index < source.len) : (index += 1) {
        const byte = source[index];
        switch (byte) {
            '#' => {
                while (index + 1 < source.len and source[index + 1] != '\n') index += 1;
            },
            ' ', '\t', '\r', '\n' => try writer.writeByte(byte),
            '{', '[' => {
                if (depth == 0) {
                    if (byte != '{') return error.InvalidDefinition;
                    if (have_definition) try writer.writeByte(',');
                    have_definition = true;
                }
                depth += 1;
                try writer.writeByte(byte);
            },
            '}', ']' => {
                if (depth == 0) return error.InvalidDefinition;
                depth -= 1;
                try writer.writeByte(byte);
            },
            '\'' => {
                if (depth == 0) return error.InvalidDefinition;
                try writer.writeByte('"');
                index += 1;
                while (index < source.len and source[index] != '\'') : (index += 1) {
                    const content = source[index];
                    if (content < 0x20 or content >= 0x7f) return error.InvalidString;
                    if (content == '\\') {
                        index += 1;
                        if (index == source.len or source[index] != '\\') return error.InvalidEscape;
                        try writer.writeAll("\\\\");
                    } else {
                        if (content == '"') try writer.writeByte('\\');
                        try writer.writeByte(content);
                    }
                }
                if (index == source.len) return error.InvalidString;
                try writer.writeByte('"');
            },
            else => {
                if (depth == 0 or byte == '"') return error.InvalidDefinition;
                try writer.writeByte(byte);
            },
        }
    }
    if (depth != 0) return error.InvalidDefinition;
    try writer.writeByte(']');
    return output.toOwnedSlice();
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 3) return error.InvalidArguments;

    var dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer dir.close(init.io);
    var schema: Schema = .{ .allocator = allocator, .io = init.io, .dir = dir };
    try schema.load("qapi-schema.json");

    const output = try std.Io.Dir.cwd().createFile(init.io, args[2], .{});
    defer output.close(init.io);
    var buffer: [8192]u8 = undefined;
    var writer = output.writer(init.io, &buffer);
    try schema.emit(&writer.interface);
    try writer.interface.flush();
}

test "QAPI comments, escapes, and consecutive dictionaries" {
    const allocator = std.testing.allocator;
    const source =
        \\# Documentation can say '"'.
        \\{ 'include': 'other.json' }
        \\{ 'enum': 'Sample', 'data': [ 'a#b', 'a"b', 'a\\b' ] } # trailing comment
    ;
    const normalized = try normalize(allocator, source);
    defer allocator.free(normalized);
    const parsed = try std.json.parseFromSlice([]const Value, allocator, normalized, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.len);
    const entries = try asArray(try required(parsed.value[1].object, "data"));
    try std.testing.expectEqualStrings("a#b", entries[0].string);
    try std.testing.expectEqualStrings("a\"b", entries[1].string);
    try std.testing.expectEqualStrings("a\\b", entries[2].string);
    try std.testing.expectError(error.InvalidString, normalize(allocator, "{ 'bad"));
}

test "schema includes resolve forward references and produce stable bindings" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(io, "nested", .default_dir);
    try temp.dir.writeFile(io, .{
        .sub_path = "qapi-schema.json",
        .data =
        \\{ 'include': 'nested/types.json' }
        \\{ 'command': 'read-result', 'returns': 'Recursive' }
        \\{ 'include': 'shared.json' }
        ,
    });
    try temp.dir.writeFile(io, .{
        .sub_path = "nested/types.json",
        .data =
        \\{ 'struct': 'Forward', 'data': { 'result': 'Recursive' } }
        \\{ 'include': '../shared.json' }
        ,
    });
    try temp.dir.writeFile(io, .{
        .sub_path = "shared.json",
        .data = "{ 'struct': 'Recursive', 'data': { '*child': 'Recursive' } }",
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var schema: Schema = .{ .allocator = allocator, .io = io, .dir = temp.dir };
    try schema.load("qapi-schema.json");
    try std.testing.expectEqual(3, schema.definitions.count());
    var first: Writer.Allocating = .init(allocator);
    var second: Writer.Allocating = .init(allocator);
    try schema.emit(&first.writer);
    try schema.emit(&second.writer);
    try std.testing.expectEqualStrings(first.written(), second.written());
    try std.testing.expect(std.mem.indexOf(u8, first.written(), "@\"child\": ?*const types.@\"Recursive\"") != null);
}
