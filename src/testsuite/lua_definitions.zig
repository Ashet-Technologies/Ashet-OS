//! Generates LuaLS library files for the testsuite's RPC interpreter.

const std = @import("std");
const model = @import("abi-parser").model;
const rpc = @import("rpc-abi");
const wire = @import("wire");

const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const Aggregate_Kind = enum { structure, union_type, bitstruct };

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 3) {
        std.log.err("usage: lua-definitions-gen <abi-json> <output-dir>", .{});
        return error.InvalidArguments;
    }

    const cwd = std.Io.Dir.cwd();
    const source = try cwd.readFileAlloc(init.io, args[1], allocator, .limited(16 * 1024 * 1024));
    const schema = (try model.from_json_str(allocator, source)).value;
    const entries = try collect_entries(allocator, schema);
    var renderer: Renderer = .{ .allocator = allocator, .schema = schema };

    const output = try cwd.createDirPathOpen(init.io, args[2], .{});
    defer output.close(init.io);

    var ashet_file = try output.createFileAtomic(init.io, "ashet.lua", .{ .replace = true });
    defer ashet_file.deinit(init.io);
    var ashet_buffer: [8192]u8 = undefined;
    var ashet_writer = ashet_file.file.writer(init.io, &ashet_buffer);
    try renderer.render_ashet(&ashet_writer.interface, entries);
    try ashet_writer.interface.flush();

    var rpc_file = try output.createFileAtomic(init.io, "rpc.lua", .{ .replace = true });
    defer rpc_file.deinit(init.io);
    var rpc_buffer: [4096]u8 = undefined;
    var rpc_writer = rpc_file.file.writer(init.io, &rpc_buffer);
    try render_rpc(&rpc_writer.interface, entries);
    try rpc_writer.interface.flush();

    var test_file = try output.createFileAtomic(init.io, "test.lua", .{ .replace = true });
    defer test_file.deinit(init.io);
    try test_file.file.writeStreamingAll(init.io, @embedFile("test_definitions.lua"));

    try ashet_file.replace(init.io);
    try rpc_file.replace(init.io);
    try test_file.replace(init.io);
}

const Buffer_Argument = struct {
    element: []const u8,
    is_array: bool,
};

const Argument = struct {
    name: []const u8,
    encoding: enum { value, bytes, inline_slice },
    nullable: bool,
    buffer: ?Buffer_Argument,
};

const Call = struct {
    schema: *const model.GenericCall,
    supported: bool,
    arguments: []const Argument,
    async_call: bool,

    fn init(comptime Codec: type, schema: *const model.GenericCall, comptime async_call: bool) !Call {
        const arguments = comptime blk: {
            const names = std.meta.fieldNames(Codec.Request);
            var result: [names.len]Argument = undefined;
            for (names, Codec.lua_nullable, Codec.lua_buffers, &result) |name, nullable, buffer, *argument| {
                const Field = @FieldType(Codec.Request, name);
                argument.* = .{
                    .name = name,
                    .encoding = if (Field == wire.Byte_String)
                        .bytes
                    else if (wire.is_inline_slice(Field))
                        .inline_slice
                    else
                        .value,
                    .nullable = nullable,
                    .buffer = if (@TypeOf(buffer) == @TypeOf(null)) null else .{
                        .element = buffer.element,
                        .is_array = buffer.is_array,
                    },
                };
            }
            break :blk result;
        };
        if (arguments.len != schema.logic_inputs.len)
            return error.MismatchedRpcSchema;
        for (&arguments, schema.logic_inputs) |argument, input| {
            if (!std.mem.eql(u8, argument.name, input.name))
                return error.MismatchedRpcSchema;
        }

        return .{
            .schema = schema,
            .supported = Codec.lua_supported,
            .arguments = &arguments,
            .async_call = async_call,
        };
    }

    fn outputs(call: Call) []const model.Parameter {
        return if (call.async_call) call.schema.native_outputs else call.schema.logic_outputs;
    }
};

const Entry = struct {
    path: []const u8,
    name: model.FQN,
    binding: union(enum) {
        call: Call,
        enumeration: *const model.Enumeration,
        resource: *const model.Resource,
        structure: *const model.Struct,
        union_type: *const model.Struct,
        bitstruct: *const model.BitStruct,
    },

    fn less_than(_: void, lhs: Entry, rhs: Entry) bool {
        return std.mem.lessThan(u8, lhs.path, rhs.path);
    }
};

fn collect_entries(allocator: Allocator, schema: model.Document) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    inline for (.{ rpc.lua_calls, rpc.lua_arcs }, .{ schema.syscalls, schema.async_calls }, .{ false, true }) |codecs, declarations, async_call| {
        inline for (codecs) |Codec| {
            if (Codec != rpc.Call.overlapped_schedule and Codec != rpc.Call.overlapped_cancel) {
                const declaration = try find_declaration(model.GenericCall, declarations, Codec.lua_path);
                try entries.append(allocator, .{
                    .path = Codec.lua_path,
                    .name = declaration.full_qualified_name,
                    .binding = .{ .call = try .init(Codec, declaration, async_call) },
                });
            }
        }
    }

    inline for (rpc.lua_enums) |entry| {
        const declaration = try find_declaration(model.Enumeration, schema.enums, entry.path);
        try entries.append(allocator, .{
            .path = entry.path,
            .name = declaration.full_qualified_name,
            .binding = .{ .enumeration = declaration },
        });
    }
    inline for (rpc.lua_resources) |entry| {
        const declaration = try find_declaration(model.Resource, schema.resources, entry.path);
        try entries.append(allocator, .{
            .path = entry.path,
            .name = declaration.full_qualified_name,
            .binding = .{ .resource = declaration },
        });
    }
    inline for (rpc.lua_aggregates) |entry| {
        const native = @typeInfo(entry.Native);
        const kind: Aggregate_Kind = if (native == .@"union") .union_type else if (native.@"struct".backing_integer != null) .bitstruct else .structure;
        const declarations = switch (kind) {
            .union_type => schema.unions,
            .bitstruct => schema.bitstructs,
            .structure => schema.structs,
        };
        const declaration = try find_declaration(std.meta.Elem(@TypeOf(declarations)), declarations, entry.path);
        try entries.append(allocator, .{
            .path = entry.path,
            .name = declaration.full_qualified_name,
            .binding = @unionInit(@FieldType(Entry, "binding"), @tagName(kind), declaration),
        });
    }

    std.mem.sort(Entry, entries.items, {}, Entry.less_than);
    return entries.items;
}

fn find_declaration(comptime T: type, declarations: []const T, path: []const u8) !*const T {
    for (declarations) |*declaration| {
        var remainder = path["ashet.".len..];
        for (declaration.full_qualified_name, 0..) |part, i| {
            if (i != 0) {
                if (!std.mem.startsWith(u8, remainder, "."))
                    break;
                remainder = remainder[1..];
            }
            if (!std.mem.startsWith(u8, remainder, part))
                break;
            remainder = remainder[part.len..];
        } else {
            if (remainder.len == 0)
                return declaration;
        }
    }
    std.log.err("RPC binding has no ABI declaration: {s}", .{path});
    return error.MismatchedRpcSchema;
}

const Renderer = struct {
    allocator: Allocator,
    schema: model.Document,
    emitted: std.StringHashMapUnmanaged(void) = .empty,
    aggregates: std.StringHashMapUnmanaged(model.FQN) = .empty,

    const Direction = enum { input, output };
    const Aggregate_Field = struct {
        name: []const u8,
        type: model.TypeIndex,
        docs: model.DocComment,
        default: bool,
    };

    fn render_ashet(renderer: *Renderer, writer: *Writer, entries: []const Entry) !void {
        for (entries) |entry| {
            switch (entry.binding) {
                .structure, .union_type, .bitstruct => try renderer.aggregates.put(renderer.allocator, entry.path, entry.name),
                else => {},
            }
        }

        try writer.writeAll(
            \\---@meta
            \\-- Generated by lua-definitions-gen. Edit the testsuite sources to update.
            \\
            \\ashet = {}
            \\
        );
        for (entries) |entry| {
            try writer.writeByte('\n');
            try renderer.open_namespaces(writer, entry);
            switch (entry.binding) {
                .call => |call| try renderer.render_call(writer, entry.name, call),
                .enumeration => |enumeration| try render_enum(writer, entry.name, enumeration),
                .resource => |resource| try render_resource(writer, entry.name, resource),
                .structure, .union_type => |structure| {
                    const fields = try renderer.allocator.alloc(Aggregate_Field, structure.native_fields.len);
                    var count: usize = 0;
                    for (structure.native_fields) |field| {
                        if (std.mem.startsWith(u8, field.name, "_reserved"))
                            continue;
                        fields[count] = .{ .name = field.name, .type = field.type, .docs = field.docs, .default = field.default != null };
                        count += 1;
                    }
                    try renderer.render_aggregate(writer, entry.name, structure.docs, fields[0..count], entry.binding == .union_type);
                },
                .bitstruct => |bitstruct| {
                    const fields = try renderer.allocator.alloc(Aggregate_Field, bitstruct.fields.len);
                    var count: usize = 0;
                    for (bitstruct.fields) |field| {
                        const name = field.name orelse continue;
                        fields[count] = .{ .name = name, .type = field.type, .docs = field.docs, .default = field.default != null };
                        count += 1;
                    }
                    try renderer.render_aggregate(writer, entry.name, bitstruct.docs, fields[0..count], false);
                },
            }
            try renderer.emitted.put(renderer.allocator, entry.path, {});
        }
        try writer.writeAll(
            \\
            \\---Waits for at least one request to complete and returns the first ready future.
            \\---@generic Future: Ashet.Rpc.Future
            \\---@param first Future
            \\---@param ... Future
            \\---@return Future
            \\function ashet.select(first, ...) end
            \\
        );
    }

    fn open_namespaces(renderer: *Renderer, writer: *Writer, entry: Entry) !void {
        var prefix_len: usize = "ashet".len;
        var declarations = renderer.schema.root;
        for (entry.name[0 .. entry.name.len - 1], 0..) |part, i| {
            prefix_len += 1 + part.len;
            const declarations_here = declarations;
            declarations = &.{};
            const namespace = try renderer.emitted.getOrPut(renderer.allocator, entry.path[0..prefix_len]);
            for (declarations_here) |declaration| {
                if (std.mem.eql(u8, model.local_name(declaration.full_qualified_name), part)) {
                    if (!namespace.found_existing)
                        try write_docs(writer, declaration.docs);
                    declarations = declaration.children;
                    break;
                }
            }
            if (!namespace.found_existing)
                try writer.print("{f} = {{}}\n\n", .{lua_path(entry.name[0 .. i + 1])});
        }
    }

    fn render_aggregate(
        renderer: *const Renderer,
        writer: *Writer,
        name: model.FQN,
        docs: model.DocComment,
        fields: []const Aggregate_Field,
        is_union: bool,
    ) !void {
        const value = type_name("Value", name);
        const fields_type = type_name("Fields", name);
        const object = type_name("Object", name);
        const input = type_name("Input", name);
        const view = type_name("Buffer", name);
        if (is_union) {
            try writer.print("---@alias {f} string\n", .{value});
            try writer.print("---@alias {f}", .{fields_type});
            for (fields, 0..) |field, i| {
                try writer.writeAll(if (i == 0) " " else "|");
                try writer.print("{{ {f}: ", .{Field_Name{ .name = field.name }});
                try renderer.write_type(writer, field.type, .input);
                try writer.writeAll(" }");
            }
            try writer.writeByte('\n');
        } else {
            try writer.print("---@class {f}\n", .{fields_type});
            try renderer.write_fields(writer, fields, .input, false);
            try writer.print("\n---@class {f}\n", .{value});
            try renderer.write_fields(writer, fields, .output, false);
        }

        try writer.print("\n---@class {f}\n", .{object});
        try renderer.write_fields(writer, fields, .output, is_union);
        if (is_union) {
            try writer.print("---@alias {f} {f}|{f}\n", .{ input, fields_type, object });
        } else {
            try writer.print("---@alias {f} {f}|{f}|{f}\n", .{ input, fields_type, object, value });
        }
        try writer.print("\n---@class {f}: Ashet.Rpc.ObjectBuffer\n", .{view});
        try renderer.write_fields(writer, fields, .output, false);

        // LuaLS uses one index type for both the returned view and values assigned to it.
        try writer.print("\n---@class {f}: Ashet.Rpc.ArrayBuffer\n---@field [integer] {f}|{f}\n", .{ type_name("ArrayBuffer", name), view, input });

        try writer.writeByte('\n');
        try write_docs(writer, docs);
        try writer.print("---@class {f}: Ashet.Rpc.AbiType\n", .{type_name("Type", name)});
        try writer.print(
            \\{f} = setmetatable({{}}, {{
            \\    ---@param fields {f}
            \\    ---@return {f}
            \\    __call = function(_, fields) end,
            \\}})
            \\
        , .{ lua_path(name), fields_type, object });
    }

    fn write_fields(renderer: *const Renderer, writer: *Writer, fields: []const Aggregate_Field, direction: Direction, union_object: bool) !void {
        for (fields) |field| {
            try writer.print("---@field {f}", .{Field_Name{ .name = field.name }});
            if (direction == .input and (field.default or renderer.resolve_type(field.type) == .optional)) {
                try writer.writeByte('?');
            }
            try writer.writeByte(' ');
            try renderer.write_type(writer, field.type, direction);
            if (union_object)
                try writer.writeAll("|nil");
            try write_summary(writer, field.docs);
            try writer.writeByte('\n');
        }
    }

    fn render_call(renderer: *const Renderer, writer: *Writer, name: model.FQN, call: Call) !void {
        const args_type = type_name("Arguments", name);
        const future_type = type_name("Future", name);
        if (call.arguments.len != 0) {
            try writer.print("---@class (exact) {f}\n", .{args_type});
            for (call.schema.logic_inputs, call.arguments) |param, argument| {
                try writer.print("---@field {f}{s} ", .{ Field_Name{ .name = param.name }, if (argument.nullable) "?" else "" });
                try renderer.write_argument(writer, param, argument);
                try write_summary(writer, param.docs);
                try writer.writeByte('\n');
            }
            try writer.writeByte('\n');
        }

        if (call.async_call) {
            try writer.print("---@class {f}: Ashet.Rpc.Future\n---@field await fun()", .{future_type});
            try renderer.write_inline_returns(writer, call);
            try writer.writeAll("\n\n");
        }

        try write_docs(writer, call.schema.docs);
        if (!call.supported)
            try writer.writeAll("--- This binding raises Unsupported when called through RPC.\n");

        if (call.async_call) {
            try writer.print("---@class {f}\n---@overload fun(", .{type_name("Operation", name)});
            try renderer.write_parameters(writer, call);
            try writer.writeByte(')');
            try renderer.write_inline_returns(writer, call);
            try writer.writeByte('\n');
            try write_named_signature(writer, args_type, call.arguments.len != 0);
            try renderer.write_inline_returns(writer, call);
            try writer.writeByte('\n');
            try writer.print("{f} = {{}}\n\n", .{lua_path(name)});
        }

        try write_named_signature(writer, args_type, call.arguments.len != 0);
        if (call.async_call and call.supported) {
            try writer.print(": {f}", .{future_type});
        } else {
            try renderer.write_inline_returns(writer, call);
        }
        try writer.writeByte('\n');
        for (call.schema.logic_inputs, call.arguments, 0..) |param, argument, i| {
            try writer.print("---@param {f} ", .{Parameter_Name{ .name = param.name, .index = i }});
            try renderer.write_argument(writer, param, argument);
            try write_summary(writer, param.docs);
            try writer.writeByte('\n');
        }
        if (call.async_call and call.supported) {
            try writer.print("---@return {f} future\n", .{future_type});
        } else if (call.supported) {
            for (call.outputs()) |output| {
                try writer.writeAll("---@return ");
                try renderer.write_type(writer, output.type, .output);
                if (is_lua_identifier(output.name))
                    try writer.print(" {s}", .{output.name});
                try write_summary(writer, output.docs);
                try writer.writeByte('\n');
            }
        }

        try writer.print("{f}{s} = function(", .{ lua_path(name), if (call.async_call) ".schedule" else "" });
        for (call.arguments, 0..) |argument, i| {
            if (i != 0)
                try writer.writeAll(", ");
            try writer.print("{f}", .{Parameter_Name{ .name = argument.name, .index = i }});
        }
        try writer.writeAll(") end\n");
    }

    fn write_parameters(renderer: *const Renderer, writer: *Writer, call: Call) !void {
        for (call.schema.logic_inputs, call.arguments, 0..) |param, argument, i| {
            if (i != 0)
                try writer.writeAll(", ");
            try writer.print("{f}: ", .{Parameter_Name{ .name = argument.name, .index = i }});
            try renderer.write_argument(writer, param, argument);
        }
    }

    fn write_inline_returns(renderer: *const Renderer, writer: *Writer, call: Call) !void {
        if (!call.supported)
            return;
        for (call.outputs(), 0..) |output, i| {
            try writer.writeAll(if (i == 0) ": " else ", ");
            try renderer.write_type(writer, output.type, .output);
        }
    }

    fn write_argument(renderer: *const Renderer, writer: *Writer, param: model.Parameter, argument: Argument) !void {
        var index = param.type;
        var abi_type = renderer.resolve_type(index);
        if (abi_type == .optional) {
            index = abi_type.optional;
            abi_type = renderer.resolve_type(index);
        }

        try renderer.write_type(writer, index, .input);
        if (argument.encoding == .bytes) {
            try writer.writeAll("|string");
        } else if (argument.encoding == .inline_slice) {
            const child = abi_type.ptr.child;
            if (is_byte(renderer.resolve_type(child)))
                try writer.writeAll("|string");
            try writer.writeAll("|(");
            try renderer.write_type(writer, child, .input);
            try writer.writeAll(")[]");
        }
        if (argument.buffer) |buffer| {
            if (buffer.is_array) {
                if (has_array_buffer(buffer.element)) {
                    try writer.writeByte('|');
                    try write_buffer_array(writer, buffer.element);
                }
            } else if (buffer.element.len == 0) {
                try writer.writeAll("|Ashet.Rpc.ObjectBuffer");
            } else if (renderer.aggregates.get(buffer.element)) |name| {
                try writer.print("|{f}", .{type_name("Buffer", name)});
            }
        }
        if (argument.nullable)
            try writer.writeAll("|nil");
    }

    fn resolve_type(renderer: *const Renderer, index: model.TypeIndex) model.Type {
        var current = index;
        while (true) {
            switch (renderer.schema.get_type(current).*) {
                .alias => |child| current = child,
                .typedef => |declaration| current = declaration.alias,
                else => |resolved| return resolved,
            }
        }
    }

    fn write_type(renderer: *const Renderer, writer: *Writer, index: model.TypeIndex, direction: Direction) error{WriteFailed}!void {
        const schema = &renderer.schema;
        switch (renderer.resolve_type(index)) {
            .optional => |child| {
                try renderer.write_type(writer, child, direction);
                try writer.writeAll("|nil");
            },
            .well_known => |primitive| {
                if (primitive == .str or primitive == .bytestr or primitive == .bytebuf) {
                    try write_slice(writer, direction);
                } else {
                    try writer.writeAll(primitive_type(primitive));
                }
            },
            .ptr => |ptr| {
                if (ptr.size == .slice) {
                    try write_slice(writer, direction);
                } else {
                    try writer.writeAll("integer");
                }
            },
            .uint, .int, .fnptr => try writer.writeAll("integer"),
            .external => try writer.writeAll("unknown"),
            .array => |array| {
                if (is_byte(renderer.resolve_type(array.child))) {
                    try writer.writeAll("string");
                } else {
                    try writer.writeByte('(');
                    try renderer.write_type(writer, array.child, direction);
                    try writer.writeAll(")[]");
                }
            },
            .@"enum" => |decl| {
                const name = schema.get_enum(decl).full_qualified_name;
                if (is_resource_enum(name)) {
                    try writer.writeAll("integer");
                    if (direction == .input)
                        try writer.print("|string|{f}", .{type_name("Value", name)});
                } else {
                    try writer.print("{f}", .{type_name("Value", name)});
                }
            },
            .resource => |decl| try writer.print("{f}", .{type_name("Value", schema.get_resource(decl).full_qualified_name)}),
            .@"struct" => |decl| try write_aggregate_type(writer, schema.get_struct(decl).full_qualified_name, direction),
            .@"union" => |decl| try write_aggregate_type(writer, schema.get_union(decl).full_qualified_name, direction),
            .bitstruct => |decl| try write_aggregate_type(writer, schema.get_bitstruct(decl).full_qualified_name, direction),
            .alias, .typedef, .unknown_named_type, .unset_magic_type => unreachable,
        }
    }
};

fn render_enum(writer: *Writer, name: model.FQN, enumeration: *const model.Enumeration) !void {
    const value = type_name("Value", name);
    try writer.print("---@class {f}: Ashet.Rpc.EnumValue\n---@field name string{s}\n\n", .{
        value,
        if (enumeration.kind == .open) "|nil" else "",
    });

    try write_docs(writer, enumeration.docs);
    try writer.print("---@class {f}: Ashet.Rpc.EnumType\n", .{type_name("Type", name)});
    for (enumeration.items) |item| {
        try writer.print("---@field {f} {f}", .{ Field_Name{ .name = item.name }, value });
        try write_summary(writer, item.docs);
        try writer.writeByte('\n');
    }
    try writer.print("{f} = {{}}\n", .{lua_path(name)});
    try writer.print("\n---@class {f}: Ashet.Rpc.ArrayBuffer\n---@field [integer] {f}{s}\n", .{
        type_name("ArrayBuffer", name),
        value,
        if (is_resource_enum(name)) "|integer" else "",
    });
}

fn render_resource(writer: *Writer, name: model.FQN, resource: *const model.Resource) !void {
    const value = type_name("Value", name);
    try writer.print("---@alias {f} integer\n\n", .{value});
    try write_docs(writer, resource.docs);
    try writer.print("---@class {f}: Ashet.Rpc.AbiType\n{f} = {{}}\n", .{ type_name("Type", name), lua_path(name) });
    try writer.print("\n---@class {f}: Ashet.Rpc.ArrayBuffer\n---@field [integer] {f}\n", .{ type_name("ArrayBuffer", name), value });
}

fn render_rpc(writer: *Writer, entries: []const Entry) !void {
    try writer.writeAll(@embedFile("rpc_definitions.lua"));
    inline for (rpc.lua_scalars) |scalar| {
        try writer.print("\n---@class Ashet.Type.rpc.{s}: Ashet.Rpc.AbiType\nrpc.{s} = {{}}\n", .{ scalar.path, scalar.path });
        try writer.print("\n---@class Ashet.ArrayBuffer.rpc.{s}: Ashet.Rpc.ArrayBuffer\n---@field [integer] {s}\n", .{
            scalar.path,
            switch (@typeInfo(scalar.Native)) {
                .bool => "boolean",
                .float => "number",
                else => "integer",
            },
        });
    }

    // Separate definitions let LuaLS select a result from the specific ABI descriptor.
    for (entries) |entry| {
        if (entry.binding == .call)
            continue;
        const descriptor = type_name("Type", entry.name);
        if (is_aggregate(entry)) {
            try writer.print(
                \\
                \\--- Allocates a single aggregate in guest memory.
                \\---@param kind {f}
                \\---@return {f}
                \\function rpc.Buffer(kind) end
                \\
            , .{ descriptor, type_name("Buffer", entry.name) });
        }
        try render_array_constructor(writer, entry.name);
    }
    inline for (rpc.lua_scalars) |scalar| {
        try render_array_constructor(writer, &.{ "rpc", scalar.path });
    }
    try writer.writeAll(
        \\
        \\--- Writes a whole buffer. Byte arrays also accept binary strings.
        \\---@overload fun(buffer: Ashet.ArrayBuffer.rpc.u8, value: string)
        \\
    );
    for (entries) |entry| {
        if (is_aggregate(entry)) {
            const input = type_name("Input", entry.name);
            try writer.print("---@overload fun(buffer: {f}, value: {f})\n", .{ type_name("Buffer", entry.name), input });
            try writer.print("---@overload fun(buffer: {f}, value: {f}[])\n", .{ type_name("ArrayBuffer", entry.name), input });
        }
    }
    try writer.writeAll(
        \\---@param buffer Ashet.Rpc.ArrayBuffer
        \\---@param value table
        \\function rpc.memset(buffer, value) end
        \\
    );

    for ([_]bool{ true, false }) |by_name| {
        for (entries) |entry| {
            if (entry.binding == .enumeration) {
                try writer.print(
                    \\
                    \\--- {s}
                    \\---@param kind {f}
                    \\---@param {s}
                    \\---@return {f}|nil
                    \\function enum.{s}(kind, {s}) end
                    \\
                , .{
                    if (by_name) "Looks up an enum value by its declared name." else "Looks up an enum value by its backing integer. Open enums accept unnamed values.",
                    type_name("Type", entry.name),
                    if (by_name) "name string" else "value integer",
                    type_name("Value", entry.name),
                    if (by_name) "from_name" else "from_value",
                    if (by_name) "name" else "value",
                });
            }
        }
    }

    for (entries) |entry| {
        if (entry.binding != .bitstruct)
            continue;
        const descriptor = type_name("Type", entry.name);
        try writer.print(
            \\
            \\--- Constructs a packed value from its backing integer.
            \\---@param kind {f}
            \\---@param value integer
            \\---@return {f}
            \\function bitstruct.from_int(kind, value) end
            \\
            \\--- Returns the backing integer of a packed value.
            \\---@param kind {f}
            \\---@param value {f}
            \\---@return integer
            \\function bitstruct.to_int(kind, value) end
            \\
        , .{ descriptor, type_name("Object", entry.name), descriptor, type_name("Input", entry.name) });
    }
}

fn render_array_constructor(writer: *Writer, name: model.FQN) Writer.Error!void {
    try writer.print(
        \\
        \\--- Allocates an array of elements in guest memory.
        \\---@param kind {f}
        \\---@param count integer
        \\---@return {f}
        \\function rpc.Buffer(kind, count) end
        \\
    , .{ type_name("Type", name), type_name("ArrayBuffer", name) });
}

fn is_aggregate(entry: Entry) bool {
    return switch (entry.binding) {
        .structure, .union_type, .bitstruct => true,
        else => false,
    };
}

fn has_array_buffer(element: []const u8) bool {
    if (std.mem.startsWith(u8, element, "ashet."))
        return true;
    inline for (rpc.lua_scalars) |scalar| {
        if (std.mem.eql(u8, element, scalar.path))
            return true;
    }
    return false;
}

fn write_buffer_array(writer: *Writer, element: []const u8) Writer.Error!void {
    const ashet_prefix = "ashet.";
    try writer.writeAll("Ashet.ArrayBuffer");
    if (std.mem.startsWith(u8, element, ashet_prefix)) {
        var parts = std.mem.splitScalar(u8, element[ashet_prefix.len..], '.');
        while (parts.next()) |part| {
            try write_type_part(writer, part);
        }
    } else {
        try writer.writeAll(".rpc");
        try write_type_part(writer, element);
    }
}

fn write_named_signature(writer: *Writer, args: Type_Name, has_params: bool) Writer.Error!void {
    if (has_params) {
        try writer.print("---@overload fun(args: {f})", .{args});
    } else {
        try writer.writeAll("---@overload fun(args: Ashet.Rpc.EmptyTable)");
    }
}

fn write_aggregate_type(writer: *Writer, name: model.FQN, direction: Renderer.Direction) Writer.Error!void {
    try writer.print("{f}", .{type_name(if (direction == .input) "Input" else "Value", name)});
}

fn write_slice(writer: *Writer, direction: Renderer.Direction) Writer.Error!void {
    try writer.writeAll("Ashet.Rpc.Slice");
    if (direction == .input)
        try writer.writeAll("|Ashet.Rpc.EmptyTable");
}

fn is_resource_enum(name: model.FQN) bool {
    return name.len == 1 and std.mem.eql(u8, name[0], "SystemResource");
}

fn primitive_type(primitive: model.StandardType) []const u8 {
    return switch (primitive) {
        .bool => "boolean",
        .f32, .f64 => "number",
        .void, .noreturn => "nil",
        .str, .bytestr, .bytebuf => "Ashet.Rpc.Slice",
        else => "integer",
    };
}

fn is_byte(abi_type: model.Type) bool {
    return (abi_type == .well_known and abi_type.well_known == .u8) or (abi_type == .uint and abi_type.uint == 8);
}

const Lua_Path = struct {
    parts: model.FQN,

    /// Writes a global access expression without changing any registered keys.
    pub fn format(path: Lua_Path, writer: *Writer) Writer.Error!void {
        try writer.writeAll("ashet");
        for (path.parts) |part| {
            if (is_lua_identifier(part)) {
                try writer.print(".{s}", .{part});
            } else {
                try writer.print("[\"{f}\"]", .{std.zig.fmtString(part)});
            }
        }
    }
};

fn lua_path(parts: model.FQN) Lua_Path {
    return .{ .parts = parts };
}

const Type_Name = struct {
    kind: []const u8,
    parts: model.FQN,

    /// Writes a qualified LuaLS type name.
    pub fn format(name: Type_Name, writer: *Writer) Writer.Error!void {
        try writer.print("Ashet.{s}", .{name.kind});
        for (name.parts) |part| {
            try write_type_part(writer, part);
        }
    }
};

fn write_type_part(writer: *Writer, part: []const u8) Writer.Error!void {
    try writer.writeByte('.');
    if (is_lua_identifier(part) and !std.mem.startsWith(u8, part, "_x_")) {
        try writer.writeAll(part);
    } else {
        try writer.writeAll("_x_");
        for (part) |byte| {
            try writer.print("{x:0>2}", .{byte});
        }
    }
}

fn type_name(kind: []const u8, parts: model.FQN) Type_Name {
    return .{ .kind = kind, .parts = parts };
}

const Field_Name = struct {
    name: []const u8,

    /// Writes a named field or an escaped LuaLS field key.
    pub fn format(field: Field_Name, writer: *Writer) Writer.Error!void {
        if (is_lua_identifier(field.name)) {
            try writer.writeAll(field.name);
        } else {
            try writer.print("[\"{f}\"]", .{std.zig.fmtString(field.name)});
        }
    }
};

const Parameter_Name = struct {
    name: []const u8,
    index: usize,

    /// Writes a local parameter name even if the corresponding ABI key is a Lua keyword.
    pub fn format(param: Parameter_Name, writer: *Writer) Writer.Error!void {
        if (is_lua_identifier(param.name) and !std.mem.startsWith(u8, param.name, "__arg")) {
            try writer.writeAll(param.name);
        } else {
            try writer.print("__arg{d}", .{param.index + 1});
        }
    }
};

fn is_lua_identifier(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_'))
        return false;
    for (name[1..]) |char| {
        if (!(std.ascii.isAlphanumeric(char) or char == '_'))
            return false;
    }
    return !lua_keywords.has(name);
}

const lua_keywords = std.StaticStringMap(void).initComptime(.{
    .{"and"},   .{"break"},    .{"do"},     .{"else"},   .{"elseif"}, .{"end"},   .{"false"},
    .{"for"},   .{"function"}, .{"goto"},   .{"if"},     .{"in"},     .{"local"}, .{"nil"},
    .{"not"},   .{"or"},       .{"repeat"}, .{"return"}, .{"then"},   .{"true"},  .{"until"},
    .{"while"},
});

fn write_docs(writer: *Writer, docs: model.DocComment) Writer.Error!void {
    for (docs.sections, 0..) |section, section_index| {
        if (section_index != 0)
            try writer.writeAll("---\n");
        if (section.kind != .main)
            try writer.print("--- **{s}**\n", .{@tagName(section.kind)});
        for (section.blocks, 0..) |block, block_index| {
            if (block_index != 0)
                try writer.writeAll("---\n");
            switch (block) {
                .paragraph => |paragraph| {
                    try writer.writeAll("--- ");
                    try write_inlines(writer, paragraph.content);
                    try writer.writeByte('\n');
                },
                inline .ordered_list, .unordered_list => |list| {
                    for (list.items, 1..) |item, i| {
                        if (block == .ordered_list) {
                            try writer.print("--- {d}. ", .{i});
                        } else {
                            try writer.writeAll("--- - ");
                        }
                        try write_inlines(writer, item);
                        try writer.writeByte('\n');
                    }
                },
                .code_block => |code| {
                    try writer.print("--- ```{s}\n", .{code.syntax orelse ""});
                    var lines = std.mem.splitScalar(u8, code.content, '\n');
                    while (lines.next()) |line| {
                        try writer.print("--- {s}\n", .{std.mem.trimEnd(u8, line, "\r")});
                    }
                    try writer.writeAll("--- ```\n");
                },
            }
        }
    }
}

fn write_summary(writer: *Writer, docs: model.DocComment) Writer.Error!void {
    for (docs.sections) |section| {
        for (section.blocks) |block| {
            if (block == .paragraph) {
                try writer.writeAll(" # ");
                try write_inlines(writer, block.paragraph.content);
                return;
            }
        }
    }
}

fn write_inlines(writer: *Writer, inlines: []const model.DocComment.Inline) Writer.Error!void {
    for (inlines) |item| {
        switch (item) {
            .text => |value| try write_single_line(writer, value.value),
            .code => |value| {
                try writer.writeByte('`');
                try write_single_line(writer, value.value);
                try writer.writeByte('`');
            },
            .ref => |value| {
                try writer.writeByte('`');
                try write_single_line(writer, value.fqn);
                try writer.writeByte('`');
            },
            .emphasis => |value| {
                try writer.writeByte('*');
                try write_inlines(writer, value.content);
                try writer.writeByte('*');
            },
            .link => |value| {
                try writer.writeByte('[');
                try write_inlines(writer, value.content);
                try writer.writeAll("](");
                try write_single_line(writer, value.url);
                try writer.writeByte(')');
            },
        }
    }
}

fn write_single_line(writer: *Writer, bytes: []const u8) Writer.Error!void {
    for (bytes) |byte| {
        try writer.writeByte(if (byte == '\r' or byte == '\n') ' ' else byte);
    }
}
