//! Runs one Lua VM for a test script and optionally attaches its RPC client.

const std = @import("std");
const rpc = @import("remote-rpc-client");
const bindings = @import("remote-rpc-lua");
const config = @import("config.zig");
const dsl = @import("dsl.zig");
const lua = bindings.c;

const State = *lua.lua_State;
var vm_key: u8 = 0;

const Invocation = union(enum) {
    load: [:0]const u8,
    call: dsl.Lua_Call,
};

/// Owns the lazy interpreter and the optional connection for a single test.
pub const VM = struct {
    client: ?rpc.Client = null,
    target: ?config.Target = null,
    session: ?bindings.Session = null,
    state: ?State = null,
    io: std.Io = undefined,
    deadline_ms: i64 = undefined,
    timed_out: bool = false,

    /// Executes one Lua statement with the existing globals and the script deadline.
    pub fn execute(vm: *VM, io: std.Io, allocator: std.mem.Allocator, script_dir: []const u8, action: dsl.Action, deadline: i64) !void {
        vm.io = io;
        vm.deadline_ms = deadline;
        if (vm.client) |*client| {
            client.deadline_ms = deadline;
        }

        const state = vm.state orelse try vm.init();
        lua.lua_settop(state, 0);

        var invocation: Invocation = switch (action) {
            .lua_load => |path| .{ .load = if (std.fs.path.isAbsolute(path))
                try allocator.dupeSentinel(u8, path, 0)
            else
                try std.fs.path.joinZ(allocator, &.{ script_dir, path }) },
            .lua_call => |call| .{ .call = call },
            else => unreachable,
        };
        defer if (invocation == .load) allocator.free(invocation.load);

        lua.lua_pushcfunction(state, invoke);
        lua.lua_pushlightuserdata(state, &invocation);
        const status = lua.lua_pcallk(state, 1, 0, 0, 0, null);
        if (vm.timed_out or vm.now() >= deadline)
            return error.ScriptTimeout;
        if (status != lua.LUA_OK)
            return error.LuaError;
    }

    /// Returns the Lua diagnostic while the failed command's stack is still live.
    pub fn error_detail(vm: *const VM) ?[]const u8 {
        const state = vm.state orelse return null;
        if (lua.lua_gettop(state) == 0)
            return null;
        return bindings.value.read_string(state, -1) catch "Lua raised a non-string error";
    }

    /// Closes the interpreter and gives outstanding RPC work a bounded cancellation attempt.
    pub fn deinit(vm: *VM) void {
        if (vm.state) |state| {
            if (vm.session) |*session| {
                session.deinit(state, 250);
            } else {
                lua.lua_close(state);
            }
            vm.state = null;
        }
        if (vm.client) |*client| {
            client.deinit();
            vm.client = null;
        }
    }

    fn init(vm: *VM) !State {
        const state = lua.luaL_newstate() orelse return error.OutOfMemory;
        vm.state = state;
        if (vm.client) |*client| {
            vm.session = .{ .client = client };
            if (vm.session.?.install(state) != lua.LUA_OK)
                return error.LuaError;
        }

        lua.lua_pushcfunction(state, configure);
        lua.lua_pushlightuserdata(state, vm);
        if (lua.lua_pcallk(state, 1, 0, 0, 0, null) != lua.LUA_OK)
            return error.LuaError;
        return state;
    }

    fn now(vm: *const VM) i64 {
        return std.Io.Clock.awake.now(vm.io).toMilliseconds();
    }
};

fn configure(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const vm: *VM = @ptrCast(@alignCast(lua.lua_touserdata(state, 1).?));
    if (vm.session == null) {
        lua.luaL_openlibs(state);
    }

    if (vm.target) |target| {
        if (vm.session != null) {
            _ = lua.lua_getglobal(state, "rpc");
        } else {
            lua.lua_newtable(state);
        }
        bindings.value.push_string(state, @tagName(target));
        lua.lua_setfield(state, -2, "target");
        bindings.value.push_string(state, @tagName(target.get_platform()));
        lua.lua_setfield(state, -2, "platform");
        lua.lua_setglobal(state, "rpc");
    }

    _ = lua.lua_getglobal(state, "os");
    lua.lua_pushcfunction(state, exit_error);
    lua.lua_setfield(state, -2, "exit");
    lua.lua_pop(state, 1);
    lua.lua_pushlightuserdata(state, vm);
    lua.lua_rawsetp(state, lua.LUA_REGISTRYINDEX, &vm_key);
    lua.lua_sethook(state, check_deadline, lua.LUA_MASKCOUNT, 1000);
    return 0;
}

fn exit_error(maybe_state: ?State) callconv(.c) c_int {
    return lua.luaL_error(maybe_state.?, "os.exit cannot exit a testsuite script");
}

fn check_deadline(maybe_state: ?State, _: [*c]lua.lua_Debug) callconv(.c) void {
    const state = maybe_state.?;
    _ = lua.lua_rawgetp(state, lua.LUA_REGISTRYINDEX, &vm_key);
    const vm: *VM = @ptrCast(@alignCast(lua.lua_touserdata(state, -1).?));
    lua.lua_pop(state, 1);
    if (vm.now() >= vm.deadline_ms) {
        vm.timed_out = true;
        // A Lua pcall can catch this error. Keep interrupting execution as it unwinds.
        lua.lua_sethook(state, check_deadline, lua.LUA_MASKCOUNT, 1);
        _ = lua.luaL_error(state, "testsuite script deadline expired");
    }
}

fn invoke(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const invocation: *const Invocation = @ptrCast(@alignCast(lua.lua_touserdata(state, 1).?));
    switch (invocation.*) {
        .load => |path| {
            if (lua.luaL_loadfilex(state, path.ptr, "t") != lua.LUA_OK)
                return lua.lua_error(state);
            lua.lua_callk(state, 0, 0, 0, null);
        },
        .call => |call| {
            const slots = std.math.cast(c_int, call.args.len + 2) orelse return lua.luaL_error(state, "too many lua-call arguments");
            lua.luaL_checkstack(state, slots, null);
            _ = lua.lua_rawgeti(state, lua.LUA_REGISTRYINDEX, lua.LUA_RIDX_GLOBALS);
            bindings.value.push_string(state, call.name);
            if (lua.lua_rawget(state, -2) != lua.LUA_TFUNCTION)
                return lua.luaL_error(state, "global '%s' is not a function", lua.lua_pushlstring(state, call.name.ptr, call.name.len));
            for (call.args) |arg| {
                bindings.value.push_string(state, arg);
            }
            lua.lua_callk(state, @intCast(call.args.len), 0, 0, null);
        },
    }
    return 0;
}
