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
    for (schema.syscalls) |call| {
        try render_call(writer, schema, call, takes_callback(schema, call, seen));
    }
    try writer.writeAll("};\npub const ARC = struct {\n");
    for (schema.async_calls) |call| {
        try render_arc(writer, schema, call, takes_callback(schema, call, seen));
    }
    try writer.writeAll("};\n");

    try render_request_alignment(writer, schema);
    try render_lua_registry(writer, "lua_calls", "Call", schema.syscalls);
    try render_lua_registry(writer, "lua_arcs", "ARC", schema.async_calls);
    try render_lua_enums(writer, schema);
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
        if (has_literal_inputs(schema, call, .arc)) {
            try writer.print("ARC.{0f}.id => wire.ARC_Storage(ARC.{0f}.Native).destroy(allocator, ARC.{0f}.Native.from_arc(arc)),\n", .{name(call)});
        } else {
            try writer.print("ARC.{0f}.id => allocator.destroy(ARC.{0f}.Native.from_arc(arc)),\n", .{name(call)});
        }
    }
    try writer.writeAll("else => unreachable,\n}\n}\n");
    try writer.flush();
    try output.replace(init.io);
}

fn render_call(writer: *std.Io.Writer, schema: model.Document, call: model.GenericCall, unsupported: bool) !void {
    const id = @backingInt(call.uid);
    if (id == 0 or id >= @backingInt(wire_memory_first))
        return error.InvalidSyscallId;
    try writer.print("pub const {f} = struct {{\npub const id: u32 = {d};\nconst function = abi.{f};\n", .{ name(call), id, path(call) });
    try render_lua_metadata(writer, schema, call, unsupported, "function");
    try writer.writeAll("/// The successful native return type before projecting it onto the wire.\npub const Lua_Result = wire.Output_Type(@TypeOf(function));\n");
    try writer.writeAll("pub const Error_Code = enum(u16) { success = 0,\n");
    for (call.errors) |err| {
        try writer.print("{f} = {d},\n", .{ std.zig.fmtId(err.name), err.value });
    }
    try writer.writeAll("_, };\n");
    try writer.writeAll("pub const Request = struct {\n");
    for (call.logic_inputs, 0..) |param, index| {
        try writer.print("{f}: wire.Wire_Type(@typeInfo(@TypeOf(function)).@\"fn\".param_types[{d}].?),\n", .{ std.zig.fmtId(param.name), index });
    }
    try writer.writeAll("};\n");
    try render_request_codecs(writer, schema, call, .syscall);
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
        try writer.writeAll("const request = wire.decode_fields(payload, Literal_Request) catch return wire.Status.bad_payload;\n");
        for (call.logic_inputs, 0..) |param, index| {
            if (is_byte_string(schema, param.type)) {
                try writer.print("const arg{d} = request.{f}.bytes() catch return wire.Status.bad_payload;\n", .{ index, std.zig.fmtId(param.name) });
            } else if (immutable_slice_alignment(schema, param.type) != null) {
                try writer.print("const arg{d} = request.{f}.resolve() catch return wire.Status.bad_payload;\n", .{ index, std.zig.fmtId(param.name) });
            } else {
                try writer.print("const arg{0d} = wire.to_abi(argument_types[{0d}], request.{1f}) catch return wire.Status.bad_payload;\n", .{ index, std.zig.fmtId(param.name) });
            }
        }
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

fn render_arc(writer: *std.Io.Writer, schema: model.Document, call: model.GenericCall, unsupported: bool) !void {
    try writer.print("pub const {f} = struct {{\npub const id: u32 = {d};\npub const Native = abi.{f};\n", .{ name(call), @backingInt(call.uid), path(call) });
    try render_lua_metadata(writer, schema, call, unsupported, "Native.init");
    try writer.writeAll("pub const Request = Native.Inputs;\n");
    try render_request_codecs(writer, schema, call, .arc);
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
    } else if (has_literal_inputs(schema, call, .arc)) {
        try render_arc_creation(writer, schema, call);
    } else {
        try writer.writeAll(
            \\    const inputs = wire.decode_fields(payload, Request) catch return error.BadPayload;
            \\    const arc = try allocator.create(Native);
            \\    arc.* = Native.new(inputs);
            \\    return &arc.arc;
            \\}
            \\
        );
    }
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

fn render_request_codecs(writer: *std.Io.Writer, schema: model.Document, call: model.GenericCall, kind: Request_Kind) !void {
    try writer.writeAll("const argument_types = @typeInfo(Lua_Arguments).@\"struct\".field_types;\n");
    try writer.writeAll("/// Logical arguments with support for inline data.\npub const Literal_Request = struct {\n");
    for (call.logic_inputs, 0..) |param, index| {
        const field = std.zig.fmtId(param.name);
        if (is_byte_string(schema, param.type)) {
            try writer.print("{f}: wire.Byte_String,\n", .{field});
        } else if (can_inline(schema, param.type, kind)) {
            try writer.print("{f}: wire.Inline_Slice(argument_types[{d}]),\n", .{ field, index });
        } else {
            try writer.print("{f}: wire.Wire_Type(argument_types[{d}]),\n", .{ field, index });
        }
    }
    try writer.writeAll(
        \\};
        \\/// Encodes a request that may include inline data.
        \\pub fn encode_literal(output: *std.Io.Writer, request: Literal_Request) !void {
        \\    try wire.put_fields(output, request);
        \\}
        \\/// Encodes a request using target addresses for slices.
        \\pub fn encode(output: *std.Io.Writer, request: Request) !void {
        \\
    );
    if (!has_literal_inputs(schema, call, kind)) {
        try writer.writeAll("try wire.put_fields(output, request);\n}\n");
        return;
    }

    try writer.writeAll("try encode_literal(output, .{\n");
    for (call.logic_inputs) |param| {
        const field = std.zig.fmtId(param.name);
        const literal = can_inline(schema, param.type, kind);
        switch (kind) {
            .syscall => {
                if (literal) {
                    try writer.print(".{0f} = .{{ .reference = request.{0f} }},\n", .{field});
                } else {
                    try writer.print(".{0f} = request.{0f},\n", .{field});
                }
            },
            .arc => switch (param.role) {
                .default => try writer.print(".{0f} = wire.from_abi(request.{0f}),\n", .{field}),
                .input_slice => |fields| {
                    try writer.print(".{f} = ", .{field});
                    if (literal) {
                        try writer.writeAll(".{ .reference = ");
                    }
                    try writer.print(".{{ .address = wire.address_bits(request.{f}), .count = request.{f} }}", .{ std.zig.fmtId(fields.ptr), std.zig.fmtId(fields.len) });
                    if (literal) {
                        try writer.writeAll(" }");
                    }
                    try writer.writeAll(",\n");
                },
                else => return error.InvalidArcInputRole,
            },
        }
    }
    try writer.writeAll("});\n}\n");
}

fn render_arc_creation(writer: *std.Io.Writer, schema: model.Document, call: model.GenericCall) !void {
    try writer.writeAll(
        \\const request = wire.decode_fields(payload, Literal_Request) catch return error.BadPayload;
        \\const Storage = wire.ARC_Storage(Native);
        \\const storage = try Storage.create(allocator,
        \\
    );
    for (call.logic_inputs) |param| {
        if (is_byte_string(schema, param.type)) {
            try writer.print("request.{f}.literal_len() + ", .{std.zig.fmtId(param.name)});
        }
    }
    try writer.writeAll(
        \\0);
        \\errdefer Storage.destroy(allocator, &storage.native);
        \\var tail = storage.literals();
        \\var inputs: Request = undefined;
        \\
    );
    for (call.logic_inputs, 0..) |param, index| {
        const field = std.zig.fmtId(param.name);
        switch (param.role) {
            .default => try writer.print("inputs.{0f} = wire.to_abi(@FieldType(Request, \"{1s}\"), request.{0f}) catch return error.BadPayload;\n", .{ field, param.name }),
            .input_slice => |fields| {
                if (is_byte_string(schema, param.type)) {
                    try writer.print("const arg{d} = request.{f}.retain(&tail) catch return error.BadPayload;\n", .{ index, field });
                } else {
                    try writer.print("const arg{0d} = wire.to_abi(argument_types[{0d}], request.{1f}) catch return error.BadPayload;\n", .{ index, field });
                }
                try writer.print("inputs.{f} = wire.address(@FieldType(Request, \"{s}\"), wire.address_bits(arg{d}.ptr));\n", .{ std.zig.fmtId(fields.ptr), fields.ptr, index });
                try writer.print("inputs.{f} = @intCast(arg{d}.len);\n", .{ std.zig.fmtId(fields.len), index });
            },
            else => return error.InvalidArcInputRole,
        }
    }
    try writer.writeAll("storage.native = Native.new(inputs);\nreturn &storage.native.arc;\n}\n");
}

fn render_request_alignment(writer: *std.Io.Writer, schema: model.Document) !void {
    var alignment: u64 = 1;
    for (schema.syscalls) |call| {
        for (call.logic_inputs) |param| {
            if (immutable_slice_alignment(schema, param.type)) |required| {
                alignment = @max(alignment, required);
            }
        }
    }
    try writer.print("/// Aligns the start of received frames for inline syscall arguments.\npub const request_alignment = {d};\n", .{alignment});
}

fn can_inline(schema: model.Document, index: model.TypeIndex, kind: Request_Kind) bool {
    return is_byte_string(schema, index) or (kind == .syscall and immutable_slice_alignment(schema, index) != null);
}

fn immutable_slice_alignment(schema: model.Document, index: model.TypeIndex) ?u64 {
    return switch (schema.get_type(index).*) {
        .ptr => |ptr| if (ptr.size == .slice and ptr.is_const) ptr.alignment.? else null,
        .alias, .optional => |child| immutable_slice_alignment(schema, child),
        .typedef => |alias| immutable_slice_alignment(schema, alias.alias),
        else => null,
    };
}

fn has_literal_inputs(schema: model.Document, call: model.GenericCall, kind: Request_Kind) bool {
    for (call.logic_inputs) |param| {
        if (can_inline(schema, param.type, kind))
            return true;
    }
    return false;
}

fn is_byte_string(schema: model.Document, index: model.TypeIndex) bool {
    return switch (schema.get_type(index).*) {
        .well_known => |known| known == .str or known == .bytestr,
        .alias => |child| is_byte_string(schema, child),
        .typedef => |alias| is_byte_string(schema, alias.alias),
        else => false,
    };
}

fn render_lua_metadata(writer: *std.Io.Writer, schema: model.Document, call: model.GenericCall, unsupported: bool, function: []const u8) !void {
    try writer.writeAll("/// The ABI namespace and name exposed to Lua.\npub const lua_path: [:0]const u8 = ");
    try write_lua_path(writer, call.full_qualified_name);
    try writer.print(
        ";\n/// Whether the RPC codec accepts calls from the host.\npub const lua_supported = {};\n" ++
            "/// Logical ABI arguments in declaration order.\npub const Lua_Arguments = std.meta.ArgsTuple(@TypeOf({s}));\n",
        .{ !unsupported, function },
    );
    try writer.writeAll("/// Which logical inputs admit a null address.\npub const lua_nullable = .{");
    for (call.logic_inputs) |param| {
        try writer.print("{},", .{is_nullable(schema, param.type)});
    }
    try writer.writeAll("};\n");
}

fn render_lua_enums(writer: *std.Io.Writer, schema: model.Document) !void {
    try writer.writeAll("/// ABI enumeration types and their Lua namespace paths.\npub const lua_enums = .{\n");
    for (schema.enums) |enumeration| {
        const parts = enumeration.full_qualified_name;
        try writer.writeAll(".{ .path = ");
        try write_lua_path(writer, parts);
        try writer.print(", .Enum = abi.{f} }},\n", .{Qualified{ .parts = parts, .separator = '.' }});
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
            try writer.print(", .Native = abi.{f}, .size = {d}, .alignment = {d} }},\n", .{
                Qualified{ .parts = parts, .separator = '.' },
                layout.size,
                layout.alignment,
            });
        }
        try render_lua_aggregates(writer, schema, decl.children);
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

fn is_nullable(schema: model.Document, index: model.TypeIndex) bool {
    return switch (schema.get_type(index).*) {
        .optional => true,
        .alias => |child| is_nullable(schema, child),
        .typedef => |alias| is_nullable(schema, alias.alias),
        else => false,
    };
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
