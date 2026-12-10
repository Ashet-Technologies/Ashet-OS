const std = @import("std");
const lua = @import("lua");
const rpc = @import("client");
const bindings = @import("lua_rpc.zig");
const value = @import("lua_value.zig");

const State = *lua.lua_State;

/// A source for the interpreter on an open RPC connection.
pub const Mode = union(enum) {
    interactive,
    expression: []const u8,
    script: []const [:0]const u8,
};

/// Runs a Lua session with one interpreter and one transport connection.
pub fn run(client: *rpc.Client, mode: Mode) !u8 {
    const state = lua.luaL_newstate() orelse return error.OutOfMemory;
    var session: bindings.Session = .{ .client = client };
    defer session.deinit(state);

    if (session.install(state) != lua.LUA_OK) {
        try report(state, client.io);
        return 1;
    }

    const status = switch (mode) {
        .interactive => return repl(state, &session),
        .expression => |source| blk: {
            const loaded = load(state, source, "=(command line)");
            break :blk if (loaded == lua.LUA_OK) lua.lua_pcallk(state, 0, 0, 0, 0, null) else loaded;
        },
        .script => |args| blk: {
            var script: Script = .{ .args = args };
            lua.lua_pushcfunction(state, run_script);
            lua.lua_pushlightuserdata(state, &script);
            break :blk lua.lua_pcallk(state, 1, 0, 0, 0, null);
        },
    };
    if (session.exit_status) |code|
        return code;
    if (status != lua.LUA_OK) {
        try report(state, client.io);
        return 1;
    }
    return 0;
}

fn repl(state: State, session: *bindings.Session) !u8 {
    const client = session.client;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(client.allocator);
    const prefix = "return ";

    while (true) {
        const continuing = source.items.len != 0;
        try std.Io.File.stdout().writeStreamingAll(client.io, if (continuing) ">> " else "> ");
        if (!continuing) {
            try source.appendSlice(client.allocator, prefix);
        }

        if (!try read_line(&source, client.allocator)) {
            if (continuing) {
                try report(state, client.io);
            }
            try std.Io.File.stdout().writeStreamingAll(client.io, "\n");
            return 0;
        }

        lua.lua_settop(state, 0);
        const expression = load(state, source.items, "=stdin");
        if (expression != lua.LUA_OK) {
            const expression_incomplete = incomplete(state, expression);
            lua.lua_pop(state, 1);
            const statement = load(state, source.items[prefix.len..], "=stdin");
            if (statement != lua.LUA_OK) {
                if (incomplete(state, statement) or expression_incomplete) {
                    if (expression_incomplete and !incomplete(state, statement)) {
                        lua.lua_pop(state, 1);
                        _ = load(state, source.items, "=stdin");
                    }
                    continue;
                }
                try report(state, client.io);
                source.clearRetainingCapacity();
                continue;
            }
        }

        const status = lua.lua_pcallk(state, 0, lua.LUA_MULTRET, 0, 0, null);
        if (session.exit_status) |code|
            return code;
        if (status != lua.LUA_OK) {
            try report(state, client.io);
        } else if (lua.lua_gettop(state) != 0) {
            const count = lua.lua_gettop(state);
            lua.lua_pushcfunction(state, print_results);
            lua.lua_insert(state, 1);
            const printed = lua.lua_pcallk(state, count, 0, 0, 0, null);
            if (session.exit_status) |code|
                return code;
            if (printed != lua.LUA_OK) {
                try report(state, client.io);
            }
        }
        source.clearRetainingCapacity();
    }
}

fn read_line(source: *std.ArrayList(u8), allocator: std.mem.Allocator) !bool {
    const start = source.items.len;
    while (true) {
        const byte = lua.getchar();
        if (byte < 0)
            return source.items.len != start;
        try source.append(allocator, @intCast(byte));
        if (byte == '\n')
            return true;
    }
}

fn load(state: State, source: []const u8, name: [:0]const u8) c_int {
    return lua.luaL_loadbufferx(state, source.ptr, source.len, name.ptr, "t");
}

fn incomplete(state: State, status: c_int) bool {
    if (status != lua.LUA_ERRSYNTAX)
        return false;
    const message = value.read_string(state, -1) catch return false;
    return std.mem.endsWith(u8, message, "<eof>");
}

fn print_results(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const count = lua.lua_gettop(state);
    _ = lua.lua_getglobal(state, "print");
    lua.lua_insert(state, 1);
    lua.lua_callk(state, count, 0, 0, null);
    return 0;
}

const Script = struct {
    args: []const [:0]const u8,
};

fn run_script(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const script: *const Script = @ptrCast(@alignCast(lua.lua_touserdata(state, 1).?));
    const args = script.args;
    const path = if (std.mem.eql(u8, args[0], "-")) null else args[0].ptr;
    lua.luaL_checkstack(state, @intCast(args.len + 2), null);
    lua.lua_createtable(state, @intCast(args.len - 1), 1);
    for (args, 0..) |arg, index| {
        value.push_string(state, arg);
        lua.lua_rawseti(state, -2, @intCast(index));
    }
    lua.lua_setglobal(state, "arg");

    if (lua.luaL_loadfilex(state, path, "t") != lua.LUA_OK)
        return lua.lua_error(state);
    for (args[1..]) |arg| {
        value.push_string(state, arg);
    }
    lua.lua_callk(state, @intCast(args.len - 1), 0, 0, null);
    return 0;
}

fn report(state: State, io: std.Io) !void {
    const message = value.read_string(state, -1) catch "Lua raised a non-string error";
    try std.Io.File.stderr().writeStreamingAll(io, message);
    try std.Io.File.stderr().writeStreamingAll(io, "\n");
    lua.lua_pop(state, 1);
}
