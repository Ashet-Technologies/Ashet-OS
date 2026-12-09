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
        try render_call(writer, call, takes_callback(schema, call, seen));
    }
    try writer.writeAll("};\npub const ARC = struct {\n");
    for (schema.async_calls) |call| {
        try render_arc(writer, call, takes_callback(schema, call, seen));
    }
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
        try writer.print("ARC.{f}.id => allocator.destroy(ARC.{f}.Native.from_arc(arc)),\n", .{ name(call), name(call) });
    }
    try writer.writeAll("else => unreachable,\n}\n}\n");
    try writer.flush();
    try output.replace(init.io);
}

fn render_call(writer: *std.Io.Writer, call: model.GenericCall, unsupported: bool) !void {
    const id = @backingInt(call.uid);
    if (id == 0 or id >= @backingInt(wire_memory_first))
        return error.InvalidSyscallId;
    try writer.print("pub const {f} = struct {{\npub const id: u32 = {d};\nconst function = abi.{f};\n", .{ name(call), id, path(call) });
    try writer.writeAll("pub const Error_Code = enum(u16) { success = 0,\n");
    for (call.errors) |err| {
        try writer.print("{f} = {d},\n", .{ std.zig.fmtId(err.name), err.value });
    }
    try writer.writeAll("_, };\n");
    try writer.writeAll("pub const Request = struct {\n");
    for (call.logic_inputs, 0..) |param, index| {
        try writer.print("{f}: wire.Wire_Type(@typeInfo(@TypeOf(function)).@\"fn\".param_types[{d}].?),\n", .{ std.zig.fmtId(param.name), index });
    }
    try writer.writeAll(
        \\};
        \\pub const Response = wire.Wire_Type(wire.Output_Type(@TypeOf(function)));
        \\/// Encodes the syscall arguments in ABI declaration order.
        \\pub fn encode(output: *std.Io.Writer, request: Request) !void {
        \\    try wire.put_fields(output, request);
        \\}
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
        for (call.logic_inputs, 0..) |param, index| {
            try writer.print("const arg{d} = wire.to_abi(@typeInfo(@TypeOf(function)).@\"fn\".param_types[{d}].?, request.{f}) catch return wire.Status.bad_payload;\n", .{ index, index, std.zig.fmtId(param.name) });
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

fn render_arc(writer: *std.Io.Writer, call: model.GenericCall, unsupported: bool) !void {
    try writer.print("pub const {f} = struct {{\npub const id: u32 = {d};\npub const Native = abi.{f};\n", .{ name(call), @backingInt(call.uid), path(call) });
    try writer.writeAll(
        \\pub const Request = Native.Inputs;
        \\pub const Response = Native.Outputs;
        \\/// Encodes the inputs to a schedule request.
        \\pub fn encode(output: *std.Io.Writer, request: Request) !void {
        \\    try wire.put_fields(output, request);
        \\}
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
