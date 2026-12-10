const std = @import("std");
const lua = @import("lua");
const abi = @import("client").abi;

const State = *lua.lua_State;
const value_metatable = "ashet.rpc.enum_value";
var type_registry_key: u8 = 0;

const Item = struct {
    name: [:0]const u8,
    number: lua.lua_Integer,
};

const Enum_Value = struct {
    kind: *const Descriptor,
    number: lua.lua_Integer,
};

/// Describes the Lua identity and valid backing values of an ABI enumeration.
pub const Descriptor = struct {
    path: [:0]const u8,
    items: []const Item,
    accepts: *const fn (lua.lua_Integer) bool,

    /// Reports whether this enumeration is the integer form of a guest resource handle.
    pub fn is_resource_handle(descriptor: *const Descriptor) bool {
        return std.mem.eql(u8, descriptor.path, "ashet.SystemResource");
    }

    fn item_name(descriptor: *const Descriptor, number: lua.lua_Integer) ?[:0]const u8 {
        for (descriptor.items) |item| {
            if (item.number == number)
                return item.name;
        }
        return null;
    }
};

/// Installs the enum constructors and shared value metatable in the Lua state.
pub fn install(state: State) void {
    lua.lua_newtable(state);
    lua.lua_rawsetp(state, lua.LUA_REGISTRYINDEX, &type_registry_key);

    _ = lua.luaL_newmetatable(state, value_metatable);
    set_function(state, "__index", value_index);
    set_function(state, "__tostring", value_to_string);
    lua.lua_pushboolean(state, 0);
    lua.lua_setfield(state, -2, "__metatable");
    lua.lua_pop(state, 1);

    lua.lua_newtable(state);
    set_function(state, "from_name", from_name);
    set_function(state, "from_value", from_value);
    lua.lua_setglobal(state, "enum");
}

/// Associates the table on top of the stack with its ABI type and adds the named values.
pub fn register_type(state: State, comptime entry: anytype) void {
    const descriptor = &Enum_Binding(entry).descriptor;
    const table = lua.lua_absindex(state, -1);

    _ = lua.lua_rawgetp(state, lua.LUA_REGISTRYINDEX, &type_registry_key);
    lua.lua_pushvalue(state, table);
    lua.lua_pushlightuserdata(state, @constCast(descriptor));
    lua.lua_rawset(state, -3);
    lua.lua_pop(state, 1);

    // Keep an identity for every live value without retaining historical open enum values.
    lua.lua_newtable(state);
    lua.lua_newtable(state);
    _ = lua.lua_pushstring(state, "v");
    lua.lua_setfield(state, -2, "__mode");
    _ = lua.lua_setmetatable(state, -2);
    lua.lua_rawsetp(state, lua.LUA_REGISTRYINDEX, descriptor);

    for (descriptor.items) |item| {
        push_number(state, descriptor, item.number);
        lua.lua_setfield(state, table, item.name.ptr);
    }
}

/// Finds the registered ABI identity for a Zig enum type.
pub fn describe(comptime E: type) ?*const Descriptor {
    inline for (abi.lua_enums) |entry| {
        if (E == entry.Enum)
            return &Enum_Binding(entry).descriptor;
    }
    return null;
}

/// Reads a Lua enum value only when it belongs to the expected Zig enum type.
pub fn read(comptime E: type, state: State, index: c_int, comptime expected: *const Descriptor) !E {
    const native = value_at(state, index) orelse return error.ExpectedEnumValue;
    if (native.kind != expected)
        return error.WrongEnumType;
    return number_to_enum(E, native.number) orelse error.InvalidEnumValue;
}

/// Pushes an ABI enum value with its type identity and backing integer.
pub fn push(state: State, descriptor: *const Descriptor, item: anytype) void {
    push_number(state, descriptor, lua_number(@backingInt(item)));
}

fn Enum_Binding(comptime entry: anytype) type {
    return struct {
        const E = entry.Enum;
        const info = @typeInfo(E).@"enum";
        const items = blk: {
            var result: [info.field_names.len]Item = undefined;
            for (info.field_names, info.field_values, &result) |name, number, *item| {
                item.* = .{ .name = name, .number = lua_number(@as(info.tag_type, number)) };
            }
            break :blk result;
        };

        const descriptor: Descriptor = .{ .path = entry.path, .items = &items, .accepts = accepts };

        fn accepts(number: lua.lua_Integer) bool {
            return number_to_enum(E, number) != null;
        }
    };
}

fn lua_number(number: anytype) lua.lua_Integer {
    return if (@TypeOf(number) == u64) @bitCast(number) else @intCast(number);
}

fn number_to_enum(comptime E: type, number: lua.lua_Integer) ?E {
    const Backing = @typeInfo(E).@"enum".tag_type;
    const backing: Backing = if (Backing == u64) @bitCast(number) else std.math.cast(Backing, number) orelse return null;
    return std.enums.fromInt(E, backing);
}

fn push_number(state: State, descriptor: *const Descriptor, number: lua.lua_Integer) void {
    lua.luaL_checkstack(state, 3, null);
    _ = lua.lua_rawgetp(state, lua.LUA_REGISTRYINDEX, descriptor);
    const cache = lua.lua_absindex(state, -1);
    _ = lua.lua_rawgeti(state, cache, number);
    if (lua.lua_isnil(state, -1)) {
        lua.lua_pop(state, 1);
        const native: *Enum_Value = @ptrCast(@alignCast(lua.lua_newuserdatauv(state, @sizeOf(Enum_Value), 0).?));
        native.* = .{ .kind = descriptor, .number = number };
        lua.luaL_setmetatable(state, value_metatable);
        lua.lua_pushvalue(state, -1);
        lua.lua_rawseti(state, cache, number);
    }
    lua.lua_remove(state, cache);
}

fn type_at(state: State, index: c_int) ?*const Descriptor {
    if (!lua.lua_istable(state, index))
        return null;

    const table = lua.lua_absindex(state, index);
    _ = lua.lua_rawgetp(state, lua.LUA_REGISTRYINDEX, &type_registry_key);
    lua.lua_pushvalue(state, table);
    const kind = lua.lua_rawget(state, -2);
    const ptr = lua.lua_touserdata(state, -1);
    lua.lua_pop(state, 2);
    if (kind != lua.LUA_TLIGHTUSERDATA)
        return null;
    return @ptrCast(@alignCast(ptr.?));
}

fn value_at(state: State, index: c_int) ?*const Enum_Value {
    const ptr = lua.luaL_testudata(state, index, value_metatable) orelse return null;
    if (lua.lua_rawlen(state, index) != @sizeOf(Enum_Value))
        return null;

    const position = lua.lua_absindex(state, index);
    const value: *const Enum_Value = @ptrCast(@alignCast(ptr));
    const kind = lua.lua_rawgetp(state, lua.LUA_REGISTRYINDEX, value.kind);
    if (kind != lua.LUA_TTABLE) {
        lua.lua_pop(state, 1);
        return null;
    }
    _ = lua.lua_rawgeti(state, -1, value.number);
    const registered = lua.lua_rawequal(state, position, -1) != 0;
    lua.lua_pop(state, 2);
    return if (registered) value else null;
}

fn from_name(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const descriptor = type_at(state, 1) orelse return lua.luaL_error(state, "enum.from_name expects an ABI enum type");
    if (lua.lua_type(state, 2) != lua.LUA_TSTRING)
        return lua.luaL_error(state, "enum.from_name expects a string");

    var len: usize = 0;
    const name = lua.lua_tolstring(state, 2, &len)[0..len];
    for (descriptor.items) |item| {
        if (std.mem.eql(u8, item.name, name)) {
            push_number(state, descriptor, item.number);
            return 1;
        }
    }
    lua.lua_pushnil(state);
    return 1;
}

fn from_value(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const descriptor = type_at(state, 1) orelse return lua.luaL_error(state, "enum.from_value expects an ABI enum type");
    if (lua.lua_isinteger(state, 2) == 0)
        return lua.luaL_error(state, "enum.from_value expects an integer");

    const number = lua.lua_tointegerx(state, 2, null);
    if (descriptor.accepts(number)) {
        push_number(state, descriptor, number);
    } else {
        lua.lua_pushnil(state);
    }
    return 1;
}

fn value_index(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const value = value_at(state, 1) orelse return 0;
    if (lua.lua_type(state, 2) != lua.LUA_TSTRING)
        return 0;

    var len: usize = 0;
    const field = lua.lua_tolstring(state, 2, &len)[0..len];
    if (std.mem.eql(u8, field, "value")) {
        lua.lua_pushinteger(state, value.number);
        return 1;
    }
    if (std.mem.eql(u8, field, "name")) {
        if (value.kind.item_name(value.number)) |name| {
            _ = lua.lua_pushstring(state, name.ptr);
            return 1;
        }
    }
    return 0;
}

fn value_to_string(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const value = value_at(state, 1) orelse return lua.luaL_error(state, "expected an ABI enum value");
    if (value.kind.item_name(value.number)) |name| {
        _ = lua.lua_pushfstring(state, "%s.%s", value.kind.path.ptr, name.ptr);
    } else {
        _ = lua.lua_pushfstring(state, "%s(%I)", value.kind.path.ptr, value.number);
    }
    return 1;
}

fn set_function(state: State, name: [:0]const u8, callback: lua.lua_CFunction) void {
    lua.lua_pushcfunction(state, callback);
    lua.lua_setfield(state, -2, name.ptr);
}
