const std = @import("std");
const lua = @import("lua");
const client = @import("client");
const wire = client.wire;
const enum_value = @import("lua_enum.zig");

const State = *lua.lua_State;
var aggregate_registry_key: u8 = 0;

const Aggregate_Type = struct {
    size: u64,
    alignment: u64,
    from_int: lua.lua_CFunction = null,
    to_int: lua.lua_CFunction = null,
};

/// Installs the ABI aggregate registry and the global bitstruct conversions.
pub fn install_aggregates(state: State) void {
    lua.lua_newtable(state);
    lua.lua_rawsetp(state, lua.LUA_REGISTRYINDEX, &aggregate_registry_key);

    lua.lua_newtable(state);
    lua.lua_pushcfunction(state, bitstruct_from_int);
    lua.lua_setfield(state, -2, "from_int");
    lua.lua_pushcfunction(state, bitstruct_to_int);
    lua.lua_setfield(state, -2, "to_int");
    lua.lua_setglobal(state, "bitstruct");
}

/// Makes the ABI type table on the stack callable and registers its value metatable.
pub fn register_aggregate(state: State, comptime entry: anytype) void {
    const Binding = Aggregate_Binding(entry);
    const table = lua.lua_absindex(state, -1);
    _ = lua.lua_rawgetp(state, lua.LUA_REGISTRYINDEX, &aggregate_registry_key);
    lua.lua_pushvalue(state, table);
    lua.lua_pushlightuserdata(state, @constCast(&Binding.descriptor));
    lua.lua_rawset(state, -3);
    lua.lua_pop(state, 1);

    _ = lua.luaL_newmetatable(state, entry.path);
    lua.lua_pushcfunction(state, Binding.index);
    lua.lua_setfield(state, -2, "__index");
    if (comptime Binding.writable) {
        lua.lua_pushcfunction(state, Binding.new_index);
        lua.lua_setfield(state, -2, "__newindex");
    }
    lua.lua_pushboolean(state, 0);
    lua.lua_setfield(state, -2, "__metatable");
    lua.lua_pop(state, 1);

    lua.lua_newtable(state);
    lua.lua_pushcfunction(state, Binding.construct);
    lua.lua_setfield(state, -2, "__call");
    lua.lua_pushboolean(state, 0);
    lua.lua_setfield(state, -2, "__metatable");
    _ = lua.lua_setmetatable(state, table);
}

/// Returns the size in bytes of an aggregate type in the guest ABI.
pub fn size_of(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const descriptor = aggregate_type_at(state, 1) orelse return lua.luaL_error(state, "rpc.sizeOf expects an ABI aggregate type");
    lua.lua_pushinteger(state, @intCast(descriptor.size));
    return 1;
}

/// Returns the alignment in bytes of an aggregate type in the guest ABI.
pub fn align_of(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const descriptor = aggregate_type_at(state, 1) orelse return lua.luaL_error(state, "rpc.alignOf expects an ABI aggregate type");
    lua.lua_pushinteger(state, @intCast(descriptor.alignment));
    return 1;
}

fn aggregate_type_at(state: State, index: c_int) ?*const Aggregate_Type {
    if (!lua.lua_istable(state, index))
        return null;

    const position = lua.lua_absindex(state, index);
    _ = lua.lua_rawgetp(state, lua.LUA_REGISTRYINDEX, &aggregate_registry_key);
    lua.lua_pushvalue(state, position);
    const kind = lua.lua_rawget(state, -2);
    const ptr = lua.lua_touserdata(state, -1);
    lua.lua_pop(state, 2);
    if (kind != lua.LUA_TLIGHTUSERDATA)
        return null;
    return @ptrCast(@alignCast(ptr.?));
}

fn bitstruct_from_int(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const descriptor = aggregate_type_at(state, 1) orelse return lua.luaL_error(state, "bitstruct.from_int expects an ABI bitstruct type");
    const convert = descriptor.from_int orelse return lua.luaL_error(state, "bitstruct.from_int expects an ABI bitstruct type");
    return convert(state);
}

fn bitstruct_to_int(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const descriptor = aggregate_type_at(state, 1) orelse return lua.luaL_error(state, "bitstruct.to_int expects an ABI bitstruct type");
    const convert = descriptor.to_int orelse return lua.luaL_error(state, "bitstruct.to_int expects an ABI bitstruct type");
    return convert(state);
}

fn Aggregate_Binding(comptime entry: anytype) type {
    const T = entry.Native;
    const info = @typeInfo(T);
    const fields = if (info == .@"union") info.@"union".field_names else info.@"struct".field_names;
    const Backing = if (info == .@"struct") info.@"struct".backing_integer else null;
    const path: [:0]const u8 = entry.path;

    return struct {
        const writable = info == .@"struct" and Backing == null;
        const descriptor: Aggregate_Type = .{
            .size = entry.size,
            .alignment = entry.alignment,
            .from_int = if (Backing != null) from_int else null,
            .to_int = if (Backing != null) to_int else null,
        };

        fn construct(maybe_state: ?State) callconv(.c) c_int {
            const state = maybe_state.?;
            if (lua.lua_gettop(state) != 2 or !lua.lua_istable(state, 2))
                return lua.luaL_error(state, "%s expects one field table", path.ptr);

            var active: usize = 0;
            const result = if (info == .@"union") read_union(T, state, 2, &active) else read(T, state, 2);
            const native = result catch |err| return fail(state, err);
            push_aggregate(state, path, native, active);
            return 1;
        }

        fn index(maybe_state: ?State) callconv(.c) c_int {
            const state = maybe_state.?;
            const member = read_string(state, 2) catch return 0;
            const storage = aggregate_at(T, state, 1, path) orelse return 0;
            const native = std.mem.bytesToValue(T, &storage.bytes);
            inline for (fields, 0..) |name, position| {
                if (comptime !std.mem.startsWith(u8, name, "_reserved")) {
                    if ((info != .@"union" or storage.active == position) and std.mem.eql(u8, name, member)) {
                        push(state, @field(native, name));
                        return 1;
                    }
                }
            }
            return 0;
        }

        fn new_index(maybe_state: ?State) callconv(.c) c_int {
            const state = maybe_state.?;
            const storage = aggregate_at(T, state, 1, path) orelse return fail(state, error.WrongAggregateType);
            const member = read_string(state, 2) catch |err| return fail(state, err);
            inline for (fields) |name| {
                if (comptime !std.mem.startsWith(u8, name, "_reserved")) {
                    if (std.mem.eql(u8, name, member)) {
                        const field_value = read(@FieldType(T, name), state, 3) catch |err| return fail(state, err);
                        var native = std.mem.bytesToValue(T, &storage.bytes);
                        @field(native, name) = field_value;
                        @memcpy(&storage.bytes, std.mem.asBytes(&native));
                        return 0;
                    }
                }
            }
            return fail(state, error.UnknownField);
        }

        fn from_int(maybe_state: ?State) callconv(.c) c_int {
            const state = maybe_state.?;
            const raw = read_int(Backing.?, state, 2) catch |err| return fail(state, err);
            push_aggregate(state, path, @as(T, @bitCast(raw)), 0);
            return 1;
        }

        fn to_int(maybe_state: ?State) callconv(.c) c_int {
            const state = maybe_state.?;
            const native = read(T, state, 2) catch |err| return fail(state, err);
            push(state, @as(Backing.?, @bitCast(native)));
            return 1;
        }

        fn fail(state: State, err: anyerror) c_int {
            return lua.luaL_error(state, "%s: %s", path.ptr, @errorName(err).ptr);
        }
    };
}

fn Aggregate_Storage(comptime T: type) type {
    return extern struct {
        active: usize,
        bytes: [@sizeOf(T)]u8,
    };
}

fn aggregate_path(comptime T: type) ?[:0]const u8 {
    inline for (client.abi.lua_aggregates) |entry| {
        if (T == entry.Native)
            return entry.path;
    }
    return null;
}

fn aggregate_at(comptime T: type, state: State, index: c_int, path: [:0]const u8) ?*Aggregate_Storage(T) {
    const ptr = lua.luaL_testudata(state, index, path.ptr) orelse return null;
    if (lua.lua_rawlen(state, index) != @sizeOf(Aggregate_Storage(T)))
        return null;
    return @ptrCast(@alignCast(ptr));
}

fn push_aggregate(state: State, path: [:0]const u8, value: anytype, active: usize) void {
    const Storage = Aggregate_Storage(@TypeOf(value));
    const storage: *Storage = @ptrCast(@alignCast(lua.lua_newuserdatauv(state, @sizeOf(Storage), 0).?));
    storage.active = active;
    @memcpy(&storage.bytes, std.mem.asBytes(&value));
    lua.luaL_setmetatable(state, path.ptr);
}

/// Reads a Lua string as bytes, including embedded zeroes.
pub fn read_string(state: State, index: c_int) ![]const u8 {
    if (lua.lua_type(state, index) != lua.LUA_TSTRING)
        return error.ExpectedString;
    var len: usize = 0;
    const bytes = lua.lua_tolstring(state, index, &len);
    return bytes[0..len];
}

/// Pushes a binary-safe Lua string.
pub fn push_string(state: State, bytes: []const u8) void {
    _ = lua.lua_pushlstring(state, bytes.ptr, bytes.len);
}

/// Reads a Lua string or a `{ptr, len}` reference for a read-only byte string.
pub fn read_byte_string(state: State, index: c_int) !wire.Byte_String {
    if (lua.lua_type(state, index) == lua.LUA_TSTRING)
        return .{ .literal = try read_string(state, index) };
    return .{ .reference = try read_wire([]const u8, state, index) };
}

/// Reads an immutable syscall slice as a Lua array or a `{ptr, len}` reference.
pub fn read_inline_slice(comptime T: type, allocator: std.mem.Allocator, state: State, index: c_int) !wire.Inline_Slice(T, true) {
    const Element = std.meta.Child(@FieldType(wire.Inline_Slice(T, true), "literal"));
    if (@typeInfo(T) == .optional and lua.lua_isnil(state, index))
        return .{ .reference = .{ .address = 0, .count = 0 } };
    if (Element == u8 and lua.lua_type(state, index) == lua.LUA_TSTRING)
        return .{ .literal = try read_string(state, index) };

    const table = try require_table(state, index);
    push_string(state, "ptr");
    _ = lua.lua_rawget(state, table);
    const reference = !lua.lua_isnil(state, -1);
    lua.lua_pop(state, 1);
    if (reference)
        return .{ .reference = try read_wire(T, state, index) };

    const count = lua.lua_rawlen(state, table);
    if (count > wire.downstream_limit / @max(1, @sizeOf(Element)))
        return error.RequestTooLarge;

    lua.lua_pushnil(state);
    var present: usize = 0;
    while (lua.lua_next(state, table) != 0) {
        const key = read_int(usize, state, -2) catch return error.ExpectedArray;
        if (key == 0 or key > count)
            return error.ExpectedArray;
        present += 1;
        lua.lua_pop(state, 1);
    }
    if (present != count)
        return error.ExpectedArray;

    const elements = try allocator.alloc(Element, count);
    for (elements, 1..) |*element, position| {
        _ = lua.lua_rawgeti(state, table, @intCast(position));
        element.* = try read(Element, state, -1);
        lua.lua_pop(state, 1);
    }
    return .{ .literal = elements };
}

/// Reads and validates a logical ABI argument in its projected wire representation.
pub fn read_wire(comptime T: type, state: State, index: c_int) !wire.Wire_Type(T) {
    switch (@typeInfo(T)) {
        .pointer, .optional => {
            if (@typeInfo(T) == .optional and lua.lua_isnoneornil(state, index)) {
                return std.mem.zeroes(wire.Wire_Type(T));
            }
            const value = try read(wire.Wire_Type(T), state, index);
            _ = try wire.to_abi(T, value);
            return value;
        },
        else => return read(T, state, index),
    }
}

/// Pushes a projected wire result using the logical ABI type's null convention.
pub fn push_wire(comptime T: type, state: State, value: wire.Wire_Type(T)) void {
    if (@typeInfo(T) == .optional) {
        const address = if (wire.Wire_Type(T) == wire.Slice) value.address else value;
        if (address == 0) {
            lua.lua_pushnil(state);
            return;
        }
    }
    push(state, value);
}

/// Reads an ABI value from Lua without dereferencing any target address.
pub fn read(comptime T: type, state: State, index: c_int) anyerror!T {
    if (comptime aggregate_path(T)) |path| {
        if (lua.lua_type(state, index) == lua.LUA_TUSERDATA) {
            const storage = aggregate_at(T, state, index, path) orelse return error.WrongAggregateType;
            return std.mem.bytesToValue(T, &storage.bytes);
        }
    }

    switch (@typeInfo(T)) {
        .int => return read_int(T, state, index),
        .float => {
            if (lua.lua_type(state, index) != lua.LUA_TNUMBER)
                return error.ExpectedNumber;
            const number = lua.lua_tonumberx(state, index, null);
            const value: T = @floatCast(number);
            if (std.math.isFinite(number) and !std.math.isFinite(value))
                return error.NumberOutOfRange;
            return value;
        },
        .bool => {
            if (lua.lua_type(state, index) != lua.LUA_TBOOLEAN)
                return error.ExpectedBoolean;
            return lua.lua_toboolean(state, index) != 0;
        },
        .@"enum" => |info| {
            if (comptime enum_value.describe(T)) |descriptor| {
                if (!descriptor.is_resource_handle() or lua.lua_type(state, index) == lua.LUA_TUSERDATA)
                    return enum_value.read(T, state, index, descriptor);
            }
            if (lua.lua_type(state, index) == lua.LUA_TSTRING) {
                return std.meta.stringToEnum(T, try read_string(state, index)) orelse error.InvalidEnumValue;
            }
            return std.enums.fromInt(T, try read_int(info.tag_type, state, index)) orelse error.InvalidEnumValue;
        },
        .pointer => |info| {
            const value = try read_wire(T, state, index);
            if (info.size == .slice and value.address == 0)
                return error.ExpectedRemoteAddress;
            return wire.to_abi(T, value);
        },
        .optional => {
            const value = try read_wire(T, state, index);
            return wire.to_abi(T, value);
        },
        .array => |info| {
            if (info.child == u8) {
                const bytes = try read_string(state, index);
                if (bytes.len != info.len)
                    return error.InvalidArrayLength;
                return bytes[0..info.len].*;
            }
            const table = try require_table(state, index);
            if (lua.lua_rawlen(state, table) != info.len)
                return error.InvalidArrayLength;
            var result: T = undefined;
            for (&result, 1..) |*item, position| {
                _ = lua.lua_rawgeti(state, table, @intCast(position));
                item.* = try read(info.child, state, -1);
                lua.lua_pop(state, 1);
            }
            return result;
        },
        .@"struct" => |info| {
            const table = try require_table(state, index);
            var result: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (comptime std.mem.startsWith(u8, name, "_reserved")) {
                    @field(result, name) = std.mem.zeroes(Field);
                } else {
                    push_string(state, field_name(T, name));
                    _ = lua.lua_rawget(state, table);
                    @field(result, name) = if (lua.lua_isnil(state, -1) and attrs.default_value_ptr != null)
                        @as(*const Field, @ptrCast(@alignCast(attrs.default_value_ptr.?))).*
                    else
                        try read(Field, state, -1);
                    lua.lua_pop(state, 1);
                }
            }
            return result;
        },
        .@"union" => return read_union(T, state, index, null),
        else => @compileError("unsupported Lua ABI input type " ++ @typeName(T)),
    }
}

fn read_union(comptime T: type, state: State, index: c_int, active: ?*usize) !T {
    const info = @typeInfo(T).@"union";
    const table = try require_table(state, index);
    lua.lua_pushnil(state);
    if (lua.lua_next(state, table) == 0)
        return error.ExpectedUnionField;
    const field = try read_string(state, -2);
    inline for (info.field_names, info.field_types, 0..) |name, Field, position| {
        if (std.mem.eql(u8, name, field)) {
            const value = try read(Field, state, -1);
            lua.lua_pop(state, 1);
            if (lua.lua_next(state, table) != 0)
                return error.ExpectedUnionField;
            if (active) |selected| {
                selected.* = position;
            }
            var bytes: [@sizeOf(T)]u8 = @splat(0);
            var writer: std.Io.Writer = .fixed(&bytes);
            try wire.put(&writer, value);
            return std.mem.bytesToValue(T, &bytes);
        }
    }
    return error.ExpectedUnionField;
}

fn read_int(comptime T: type, state: State, index: c_int) !T {
    if (lua.lua_isinteger(state, index) == 0)
        return error.ExpectedInteger;
    const value: i64 = lua.lua_tointegerx(state, index, null);
    if (T == u64)
        return @bitCast(value);
    return std.math.cast(T, value) orelse error.IntegerOutOfRange;
}

fn require_table(state: State, index: c_int) !c_int {
    if (!lua.lua_istable(state, index))
        return error.ExpectedTable;
    if (lua.lua_checkstack(state, 3) == 0)
        return error.LuaStackFull;
    return lua.lua_absindex(state, index);
}

/// Pushes an ABI field, with addresses represented as Lua integers.
pub fn push(state: State, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => lua.lua_pushinteger(state, if (T == u64) @bitCast(value) else @intCast(value)),
        .float => lua.lua_pushnumber(state, @floatCast(value)),
        .bool => lua.lua_pushboolean(state, @intFromBool(value)),
        .@"enum" => {
            if (comptime enum_value.describe(T)) |descriptor| {
                if (comptime !descriptor.is_resource_handle()) {
                    enum_value.push(state, descriptor, value);
                    return;
                }
            }
            push(state, @backingInt(value));
        },
        .pointer, .optional => push_wire(T, state, wire.from_abi(value)),
        .array => |info| {
            check_stack(state);
            if (info.child == u8) {
                push_string(state, &value);
            } else {
                lua.lua_createtable(state, @intCast(info.len), 0);
                for (value, 1..) |item, position| {
                    push(state, item);
                    lua.lua_rawseti(state, -2, @intCast(position));
                }
            }
        },
        .@"struct" => |info| {
            check_stack(state);
            lua.lua_createtable(state, 0, @intCast(info.field_names.len));
            inline for (info.field_names) |name| {
                if (comptime !std.mem.startsWith(u8, name, "_reserved")) {
                    push(state, @field(value, name));
                    lua.lua_setfield(state, -2, field_name(T, name).ptr);
                }
            }
        },
        .@"union" => push_string(state, std.mem.asBytes(&value)),
        else => @compileError("unsupported Lua ABI output type " ++ @typeName(T)),
    }
}

fn field_name(comptime T: type, comptime name: [:0]const u8) [:0]const u8 {
    if (T == wire.Slice)
        return if (std.mem.eql(u8, name, "address")) "ptr" else "len";
    return name;
}

fn check_stack(state: State) void {
    lua.luaL_checkstack(state, 3, null);
}
