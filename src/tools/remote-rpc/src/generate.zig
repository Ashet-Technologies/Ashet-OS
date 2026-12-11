const std = @import("std");
const model = @import("abi-parser").model;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 3)
        return error.ExpectedSchemaAndOutput;
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(16 * 1024 * 1024));
    const schema = (try model.from_json_str(allocator, source)).value;
    const seen = try allocator.alloc(bool, schema.types.len);

    var output = try std.Io.Dir.cwd().createFileAtomic(init.io, args[2], .{ .replace = true });
    defer output.deinit(init.io);
    var buffer: [4096]u8 = undefined;
    var file = output.file.writer(init.io, &buffer);
    const writer = &file.interface;
    try writer.writeAll(
        \\const std = @import("std");
        \\const abi = @import("abi");
        \\const wire = @import("wire");
        \\pub const Call = struct {
        \\
    );
    var request_alignment: u64 = 1;
    for (schema.syscalls) |call| {
        const arguments = try classify_arguments(allocator, schema, call, .syscall);
        for (arguments) |argument| {
            if (argument.encoding == .aligned_slice) {
                request_alignment = @max(request_alignment, argument.encoding.aligned_slice);
            }
        }
        try render_call(writer, schema, call, arguments, takes_callback(schema, call, seen));
    }
    try writer.writeAll("};\npub const ARC = struct {\n");
    for (schema.async_calls) |call| {
        const arguments = try classify_arguments(allocator, schema, call, .arc);
        try render_arc(writer, schema, call, arguments, takes_callback(schema, call, seen));
    }
    try writer.writeAll("};\n");

    try writer.print("/// Aligns received frames for inline syscall arguments.\npub const request_alignment = {d};\n", .{request_alignment});
    try render_lua_registry(writer, "lua_calls", "Call", schema.syscalls);
    try render_lua_registry(writer, "lua_arcs", "ARC", schema.async_calls);
    try render_lua_enums(writer, schema);
    try render_lua_scalars(writer, schema);
    try writer.writeAll("/// ABI aggregates and their guest layouts, registered in the Lua interpreter.\npub const lua_aggregates = .{\n");
    try render_lua_aggregates(writer, schema, schema.root);
    try writer.writeAll("};\n");

    try writer.writeAll("/// Decodes and invokes a syscall by ABI ID, then encodes its result.\n");
    try render_lookup(writer, "invoke", "Call", schema.syscalls, "id: u32, payload: []const u8, output: *std.Io.Writer, ack: anytype", "!wire.Status", "invoke(payload, output, ack)", "wire.Status.unknown_syscall");
    try writer.writeAll("/// Allocates and initializes an ARC from an encoded schedule payload.\n");
    try render_lookup(writer, "create_arc", "ARC", schema.async_calls, "id: u32, allocator: std.mem.Allocator, payload: []const u8", "error{UnknownArc, BadPayload, Unsupported, OutOfMemory}!*abi.overlapped.ARC", "create(allocator, payload)", "error.UnknownArc");

    try writer.writeAll("/// Encodes the outputs of a completed ARC and returns its status.\n");
    try writer.writeAll("pub fn complete_arc(arc: *abi.overlapped.ARC, output: *std.Io.Writer) !wire.Status {\nreturn switch (@intFromEnum(arc.type)) {\n");
    for (schema.async_calls) |call| {
        try writer.print("ARC.{f}.id => ARC.{f}.complete(arc, output),\n", .{ name(call), name(call) });
    }
    try writer.writeAll("else => unreachable,\n};\n}\n");
    try writer.writeAll("/// Frees an ARC allocated by create_arc.\n");
    try writer.writeAll("pub fn destroy_arc(allocator: std.mem.Allocator, arc: *abi.overlapped.ARC) void {\nswitch (@intFromEnum(arc.type)) {\n");
    for (schema.async_calls) |call| {
        try writer.print("ARC.{f}.id => ARC.{f}.destroy(allocator, arc),\n", .{ name(call), name(call) });
    }
    try writer.writeAll("else => unreachable,\n}\n}\n");
    try writer.flush();
    try output.replace(init.io);
}

fn render_call(writer: *std.Io.Writer, schema: model.Document, call: model.GenericCall, arguments: []const Argument, unsupported: bool) !void {
    const id = @backingInt(call.uid);
    if (id == 0 or id >= @backingInt(wire_memory_first))
        return error.InvalidSyscallId;
    try writer.print("pub const {f} = struct {{\npub const id: u32 = {d};\nconst function = abi.{f};\n", .{ name(call), id, path(call) });
    try render_request(writer, schema, call, arguments, unsupported, "function");
    try writer.writeAll("/// The successful native return type before projecting it onto the wire.\npub const Lua_Result = wire.Output_Type(@TypeOf(function));\n");
    try writer.writeAll("pub const Error_Code = enum(u16) { success = 0,\n");
    for (call.errors) |err| {
        try writer.print("{f} = {d},\n", .{ std.zig.fmtId(err.name), err.value });
    }
    try writer.writeAll("_, };\n");
    try writer.writeAll(
        \\pub const Response = wire.Wire_Type(wire.Output_Type(@TypeOf(function)));
        \\/// Decodes the result of a successful syscall.
        \\pub fn decode(payload: []const u8) !Response {
        \\    return wire.decode_value(payload, Response);
        \\}
        \\
    );
    try writer.writeAll("fn invoke(payload: []const u8, output: *std.Io.Writer, ack: anytype) !wire.Status {\n");
    if (unsupported) {
        try writer.writeAll(
            \\    _ = payload;
            \\    _ = output;
            \\    _ = ack;
            \\    return wire.Status.unsupported;
            \\}
            \\};
            \\
        );
        return;
    }
    if (call.logic_inputs.len == 0) {
        try writer.writeAll(
            \\    if (payload.len != 0)
            \\        return wire.Status.bad_payload;
            \\
        );
    } else {
        try writer.writeAll("const request = wire.decode_fields(payload, Request) catch return wire.Status.bad_payload;\n");
        try render_arguments(writer, call, arguments, .syscall);
    }

    if (call.no_return) {
        try writer.writeAll("_ = output;\ntry ack.send();\n");
    } else {
        try writer.writeAll("_ = ack;\nconst result = ");
    }
    try writer.writeAll("function(");
    for (call.logic_inputs, 0..) |_, index| {
        try writer.print("arg{d},", .{index});
    }
    try writer.writeByte(')');
    if (call.errors.len != 0) {
        try writer.writeAll(" catch |err| return switch (err) {\n");
        for (call.errors) |err| {
            try writer.print("error.{f} => @fromBackingInt({d}),\n", .{ std.zig.fmtId(err.name), err.value });
        }
        try writer.writeAll("error.Unexpected => wire.Status.from_error(error.Unexpected),\n}");
    }
    try writer.writeAll(";\n");
    if (!call.no_return) {
        try writer.writeAll("try wire.put(output, wire.from_abi(result));\nreturn .success;\n");
    }
    try writer.writeAll("}\n};\n");
}

const wire_memory_first = @import("wire").Memory_Call.alloc;

fn render_arc(writer: *std.Io.Writer, schema: model.Document, call: model.GenericCall, arguments: []const Argument, unsupported: bool) !void {
    try writer.print("pub const {f} = struct {{\npub const id: u32 = {d};\npub const Native = abi.{f};\n", .{ name(call), @backingInt(call.uid), path(call) });
    try render_request(writer, schema, call, arguments, unsupported, "Native.init");
    const retain_bytes = for (arguments) |argument| {
        if (argument.encoding == .bytes)
            break true;
    } else false;
    try writer.writeAll(
        \\pub const Response = Native.Outputs;
        \\/// Decodes the outputs of a successful ARC completion.
        \\pub fn decode(payload: []const u8) !Response {
        \\    return wire.decode_fields(payload, Response);
        \\}
        \\fn create(allocator: std.mem.Allocator, payload: []const u8) !*abi.overlapped.ARC {
        \\
    );
    if (unsupported) {
        try writer.writeAll(
            \\    _ = allocator;
            \\    _ = payload;
            \\    return error.Unsupported;
            \\}
            \\
        );
    } else {
        try render_arc_creation(writer, call, arguments, retain_bytes);
    }
    try writer.writeAll("fn destroy(allocator: std.mem.Allocator, arc: *abi.overlapped.ARC) void {\n");
    if (retain_bytes) {
        try writer.writeAll("wire.ARC_Storage(Native).destroy(allocator, Native.from_arc(arc));\n");
    } else {
        try writer.writeAll("allocator.destroy(Native.from_arc(arc));\n");
    }
    try writer.writeAll("}\n");
    try writer.writeAll(
        \\fn complete(arc: *abi.overlapped.ARC, output: *std.Io.Writer) !wire.Status {
        \\    const instance = Native.from_arc(arc);
        \\    const status: wire.Status = @fromBackingInt(@backingInt(instance.error_code));
        \\    if (status == .success) {
        \\        try wire.put_fields(output, instance.outputs);
        \\    }
        \\    return status;
        \\}
        \\};
        \\
    );
}

const Request_Kind = enum { syscall, arc };

const Argument = struct {
    encoding: union(enum) { value, bytes, aligned_slice: u64 } = .value,
    nullable: bool = false,
};

fn classify_arguments(allocator: std.mem.Allocator, schema: model.Document, call: model.GenericCall, kind: Request_Kind) ![]Argument {
    const arguments = try allocator.alloc(Argument, call.logic_inputs.len);
    for (arguments, call.logic_inputs) |*argument, param| {
        argument.* = classify_argument(schema, param.type, kind);
    }
    return arguments;
}

fn classify_argument(schema: model.Document, index: model.TypeIndex, kind: Request_Kind) Argument {
    return switch (schema.get_type(index).*) {
        .alias => |child| classify_argument(schema, child, kind),
        .typedef => |alias| classify_argument(schema, alias.alias, kind),
        .optional => |child| blk: {
            var argument = classify_argument(schema, child, kind);
            argument.nullable = true;
            if (argument.encoding == .bytes) {
                argument.encoding = .value;
            }
            break :blk argument;
        },
        .well_known => |known| .{ .encoding = if (known == .str or known == .bytestr) .bytes else .value },
        .ptr => |ptr| if (kind == .syscall and ptr.size == .slice and ptr.is_const)
            .{ .encoding = .{ .aligned_slice = ptr.alignment.? } }
        else
            .{},
        else => .{},
    };
}

fn render_request(writer: *std.Io.Writer, schema: model.Document, call: model.GenericCall, arguments: []const Argument, unsupported: bool, function: []const u8) !void {
    try writer.writeAll("/// The ABI namespace and name exposed to Lua.\npub const lua_path: [:0]const u8 = ");
    try write_lua_path(writer, call.full_qualified_name);
    try writer.print(
        ";\n/// Whether the RPC codec accepts calls from the host.\npub const lua_supported = {};\n" ++
            "/// Logical ABI argument types in declaration order.\npub const argument_types = @typeInfo(std.meta.ArgsTuple(@TypeOf({s}))).@\"struct\".field_types;\n",
        .{ !unsupported, function },
    );
    try writer.writeAll("/// Which logical inputs admit a null address.\npub const lua_nullable = .{");
    for (arguments) |argument| {
        try writer.print("{},", .{argument.nullable});
    }
    try writer.writeAll("};\n/// The guest data pointer accepted by each Lua argument, if any.\npub const lua_buffers = .{");
    for (call.logic_inputs) |param| {
        try render_buffer_argument(writer, schema, param.type);
        try writer.writeByte(',');
    }
    try writer.writeAll("};\n/// Logical arguments carried by the request frame.\npub const Request = struct {\n");
    for (call.logic_inputs, arguments, 0..) |param, argument, index| {
        const field = std.zig.fmtId(param.name);
        switch (argument.encoding) {
            .bytes => try writer.print("{f}: wire.Byte_String,\n", .{field}),
            .aligned_slice => try writer.print("{f}: wire.Inline_Slice(argument_types[{d}], true),\n", .{ field, index }),
            .value => try writer.print("{f}: wire.Wire_Type(argument_types[{d}]),\n", .{ field, index }),
        }
    }
    try writer.writeAll("};\n");
}

fn render_arguments(writer: *std.Io.Writer, call: model.GenericCall, arguments: []const Argument, kind: Request_Kind) !void {
    const bad_payload = if (kind == .arc) "error.BadPayload" else "wire.Status.bad_payload";
    for (call.logic_inputs, arguments, 0..) |param, argument, index| {
        const field = std.zig.fmtId(param.name);
        switch (argument.encoding) {
            .bytes => try writer.print("const arg{d} = request.{f}.{s} catch return {s};\n", .{
                index, field, if (kind == .arc) "retain(&tail)" else "resolve()", bad_payload,
            }),
            .aligned_slice => try writer.print("const arg{d} = request.{f}.resolve() catch return {s};\n", .{ index, field, bad_payload }),
            .value => try writer.print("const arg{0d} = wire.to_abi(argument_types[{0d}], request.{1f}) catch return {2s};\n", .{ index, field, bad_payload }),
        }
    }
}

fn render_arc_creation(writer: *std.Io.Writer, call: model.GenericCall, arguments: []const Argument, retain_bytes: bool) !void {
    if (arguments.len == 0) {
        try writer.writeAll("if (payload.len != 0)\n    return error.BadPayload;\n");
    } else {
        try writer.writeAll("const request = wire.decode_fields(payload, Request) catch return error.BadPayload;\n");
    }
    if (retain_bytes) {
        try writer.writeAll("const Storage = wire.ARC_Storage(Native);\nconst storage = try Storage.create(allocator, ");
        for (call.logic_inputs, arguments) |param, argument| {
            if (argument.encoding == .bytes) {
                try writer.print("request.{f}.literal_len() + ", .{std.zig.fmtId(param.name)});
            }
        }
        try writer.writeAll("0);\nerrdefer Storage.destroy(allocator, &storage.native);\nvar tail = storage.literals();\nconst native = &storage.native;\n");
    } else {
        try writer.writeAll("const native = try allocator.create(Native);\nerrdefer allocator.destroy(native);\n");
    }
    try render_arguments(writer, call, arguments, .arc);
    try writer.writeAll("native.* = Native.init(");
    for (arguments, 0..) |_, index| {
        try writer.print("arg{d},", .{index});
    }
    try writer.writeAll(");\nreturn &native.arc;\n}\n");
}

fn render_lua_enums(writer: *std.Io.Writer, schema: model.Document) !void {
    try writer.writeAll("/// ABI enumeration types and their Lua namespace paths.\npub const lua_enums = .{\n");
    for (schema.enums) |enumeration| {
        const parts = enumeration.full_qualified_name;
        try writer.writeAll(".{ .path = ");
        try write_lua_path(writer, parts);
        const layout = enumeration.backing_type.abi_placement();
        try writer.print(", .Enum = abi.{f}, .size = {d}, .alignment = {d} }},\n", .{
            Qualified{ .parts = parts, .separator = '.' }, layout.size, layout.alignment,
        });
    }
    try writer.writeAll("};\n");
}

fn render_lua_scalars(writer: *std.Io.Writer, schema: model.Document) !void {
    try writer.writeAll("/// Primitive guest types exposed under rpc.\npub const lua_scalars = .{\n");
    const scalars: []const model.StandardType = &.{ .bool, .u8, .u16, .u32, .u64, .i8, .i16, .i32, .i64, .usize, .isize, .f32, .f64 };
    for (scalars) |scalar| {
        const layout = scalar.abi_placement();
        try writer.print(".{{ .path = \"{s}\", .Native = ", .{@tagName(scalar)});
        switch (scalar) {
            .usize => try writer.print("u{d}", .{model.pointer_size * 8}),
            .isize => try writer.print("i{d}", .{model.pointer_size * 8}),
            else => try writer.writeAll(@tagName(scalar)),
        }
        try writer.print(", .size = {d}, .alignment = {d} }},\n", .{ layout.size, layout.alignment });
    }
    try writer.writeAll("};\n/// Resource handle types with integer Lua values.\npub const lua_resources = .{\n");
    for (schema.resources) |resource| {
        const parts = resource.full_qualified_name;
        try writer.writeAll(".{ .path = ");
        try write_lua_path(writer, parts);
        try writer.print(", .Native = abi.{f}, .size = {d}, .alignment = {d} }},\n", .{
            Qualified{ .parts = parts, .separator = '.' }, model.pointer_size, model.pointer_size,
        });
    }
    try writer.writeAll("};\n");
}

fn render_lua_aggregates(writer: *std.Io.Writer, schema: model.Document, declarations: []const model.Declaration) !void {
    for (declarations) |decl| {
        const placement: ?model.MemoryPlacement = switch (decl.data) {
            .@"struct", .@"union" => |index| schema.get_type_placement(index),
            .bitstruct => |index| schema.get_bitstruct(index).backing_type.abi_placement(),
            else => null,
        };
        if (placement) |layout| {
            const parts = decl.full_qualified_name;
            try writer.writeAll(".{ .path = ");
            try write_lua_path(writer, parts);
            try writer.print(", .Native = abi.{f}, .size = {d}, .alignment = {d}, .offsets = .{{", .{
                Qualified{ .parts = parts, .separator = '.' },
                layout.size,
                layout.alignment,
            });
            const fields: []const model.StructField = switch (decl.data) {
                .@"struct" => |index| schema.get_struct(schema.get_type(index).@"struct").native_fields,
                .@"union" => |index| schema.get_union(schema.get_type(index).@"union").native_fields,
                else => &.{},
            };
            for (fields) |field| {
                try writer.print("{d},", .{field.offset.?});
            }
            try writer.writeAll("} },\n");
        }
        try render_lua_aggregates(writer, schema, decl.children);
    }
}

fn resolved_type(schema: model.Document, index: model.TypeIndex) model.Type {
    return switch (schema.get_type(index).*) {
        .alias => |child| resolved_type(schema, child),
        .typedef => |alias| resolved_type(schema, alias.alias),
        else => |ty| ty,
    };
}

fn render_buffer_argument(writer: *std.Io.Writer, schema: model.Document, index: model.TypeIndex) !void {
    switch (resolved_type(schema, index)) {
        .optional => |child| try render_buffer_argument(writer, schema, child),
        .well_known => |known| switch (known) {
            .str, .bytestr, .bytebuf => try writer.writeAll(".{ .element = \"u8\", .is_array = true, .length = 0, .alignment = 1 }"),
            .anyptr => try writer.writeAll(".{ .element = \"\", .is_array = false, .length = 0, .alignment = 1 }"),
            else => try writer.writeAll("null"),
        },
        .ptr => |ptr| {
            const pointee = resolved_type(schema, ptr.child);
            const fixed = ptr.size == .one and pointee == .array;
            const element = if (fixed) resolved_type(schema, pointee.array.child) else pointee;
            const path_parts: ?model.FQN = switch (element) {
                .@"struct" => |decl| schema.get_struct(decl).full_qualified_name,
                .@"union" => |decl| schema.get_union(decl).full_qualified_name,
                .@"enum" => |decl| schema.get_enum(decl).full_qualified_name,
                .bitstruct => |decl| schema.get_bitstruct(decl).full_qualified_name,
                .resource => |decl| schema.get_resource(decl).full_qualified_name,
                .well_known => null,
                else => return writer.writeAll("null"),
            };
            try writer.writeAll(".{ .element = ");
            if (path_parts) |parts| {
                try write_lua_path(writer, parts);
            } else {
                try writer.print("\"{s}\"", .{@tagName(element.well_known)});
            }
            try writer.print(", .is_array = {}, .length = {d}, .alignment = {d} }}", .{
                fixed or ptr.size != .one, if (fixed) pointee.array.size else 0, ptr.alignment.?,
            });
        },
        else => try writer.writeAll("null"),
    }
}

fn write_lua_path(writer: *std.Io.Writer, parts: model.FQN) !void {
    try writer.writeAll("\"ashet.");
    for (parts, 0..) |part, index| {
        if (index != 0) {
            try writer.writeByte('.');
        }
        try writer.print("{f}", .{std.zig.fmtString(part)});
    }
    try writer.writeByte('"');
}

fn render_lua_registry(writer: *std.Io.Writer, registry: []const u8, container: []const u8, calls: []const model.GenericCall) !void {
    try writer.print("/// The generated codecs registered in the Lua interpreter.\npub const {s} = .{{\n", .{registry});
    for (calls) |call| {
        try writer.print("{s}.{f},\n", .{ container, name(call) });
    }
    try writer.writeAll("};\n");
}

fn render_lookup(
    writer: *std.Io.Writer,
    function: []const u8,
    container: []const u8,
    calls: []const model.GenericCall,
    params: []const u8,
    result: []const u8,
    invocation: []const u8,
    fallback: []const u8,
) !void {
    try writer.print("pub fn {s}({s}) {s} {{\nreturn switch (id) {{\n", .{ function, params, result });
    for (calls) |call| {
        try writer.print("{s}.{f}.id => {s}.{f}.{s},\n", .{ container, name(call), container, name(call), invocation });
    }
    try writer.print("else => {s},\n}};\n}}\n", .{fallback});
}

const Qualified = struct {
    parts: model.FQN,
    separator: u8,

    /// Writes a qualified ABI name as a Zig path or a single identifier.
    pub fn format(value: Qualified, writer: *std.Io.Writer) !void {
        if (value.separator == '_') {
            var buffer: [1024]u8 = undefined;
            var joined: std.Io.Writer = .fixed(&buffer);
            for (value.parts, 0..) |part, index| {
                if (index != 0) {
                    try joined.writeByte('_');
                }
                try joined.writeAll(part);
            }
            return writer.print("{f}", .{std.zig.fmtId(joined.buffered())});
        }
        for (value.parts, 0..) |part, index| {
            if (index != 0) {
                try writer.writeByte(value.separator);
            }
            try writer.print("{f}", .{std.zig.fmtId(part)});
        }
    }
};

fn path(call: model.GenericCall) Qualified {
    return .{ .parts = call.full_qualified_name, .separator = '.' };
}

fn name(call: model.GenericCall) Qualified {
    return .{ .parts = call.full_qualified_name, .separator = '_' };
}

fn takes_callback(schema: model.Document, call: model.GenericCall, seen: []bool) bool {
    @memset(seen, false);
    for (call.logic_inputs) |input| {
        if (contains_callback(schema, input.type, seen))
            return true;
    }
    return false;
}

fn contains_callback(schema: model.Document, index: model.TypeIndex, seen: []bool) bool {
    const visited = &seen[@backingInt(index)];
    if (visited.*)
        return false;
    visited.* = true;
    return switch (schema.get_type(index).*) {
        .fnptr => true,
        .well_known => |known| known == .anyfnptr,
        .alias, .optional => |child| contains_callback(schema, child, seen),
        .typedef => |alias| contains_callback(schema, alias.alias, seen),
        // A writable buffer can be used to return function addresses. It
        // does not supply a callback for the kernel to invoke.
        .ptr => |ptr| ptr.is_const and contains_callback(schema, ptr.child, seen),
        .array => |array| contains_callback(schema, array.child, seen),
        .@"struct" => |decl| fields_contain_callback(schema, schema.get_struct(decl).logic_fields, seen),
        .@"union" => |decl| fields_contain_callback(schema, schema.get_union(decl).logic_fields, seen),
        else => false,
    };
}

fn fields_contain_callback(schema: model.Document, fields: []const model.StructField, seen: []bool) bool {
    for (fields) |field| {
        if (contains_callback(schema, field.type, seen))
            return true;
    }
    return false;
}
