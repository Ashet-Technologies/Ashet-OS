//! Compiles and runs a single Lua test with guest RPC and runner operations.

const std = @import("std");
const abi = @import("ashet-abi");
const rpc = @import("remote-rpc-client");
const bindings = @import("remote-rpc-lua");
const config = @import("config.zig");
const duration = @import("duration.zig");
const input = @import("input.zig");
const lua = bindings.c;
const value = bindings.value;

const State = *lua.lua_State;
var vm_key: u8 = 0;

/// Owns the interpreter and its guest RPC connection for one test.
pub const VM = struct {
    state: ?State = null,
    client: ?rpc.Client = null,
    session: ?bindings.Session = null,
    host: ?*anyopaque = null,
    script_dir: []const u8 = undefined,
    deadline_ms: i64 = undefined,
    timed_out: bool = false,

    /// Compiles a text chunk without executing it or opening any libraries.
    pub fn compile(vm: *VM, allocator: std.mem.Allocator, path: []const u8, source: []const u8) !void {
        const name = try std.fmt.allocPrintSentinel(allocator, "@{s}", .{path}, 0);
        defer allocator.free(name);

        const state = lua.luaL_newstate() orelse return error.OutOfMemory;
        vm.state = state;
        if (lua.luaL_loadbufferx(state, source.ptr, source.len, name.ptr, "t") != lua.LUA_OK)
            return error.LuaError;
    }

    /// Executes the compiled chunk using the connected guest and the script deadline.
    pub fn execute(vm: *VM, host: anytype, target: config.Target, script_dir: []const u8, deadline: i64) !void {
        const Client_Host = @TypeOf(host.*);
        const api = Test_API(Client_Host);
        const state = vm.state.?;
        const client = &vm.client.?;

        const sep = std.fs.path.sep;
        const module_prefix = try std.fmt.allocPrint(host.allocator, "{s}{c}?.lua;{s}{c}?{c}init.lua;", .{ script_dir, sep, script_dir, sep, sep });
        defer host.allocator.free(module_prefix);

        vm.script_dir = script_dir;
        vm.deadline_ms = deadline;
        client.deadline_ms = deadline;
        vm.session = .{ .client = client };
        if (vm.session.?.install(state) != lua.LUA_OK)
            return error.LuaError;

        vm.host = host;
        defer vm.host = null;

        lua.lua_pushcfunction(state, api.configure);
        lua.lua_pushlightuserdata(state, vm);
        value.push_string(state, @tagName(target));
        value.push_string(state, @tagName(target.get_platform()));
        value.push_string(state, module_prefix);
        if (lua.lua_pcallk(state, 4, 0, 0, 0, null) != lua.LUA_OK)
            return error.LuaError;

        lua.lua_pushcfunction(state, traceback);
        lua.lua_rotate(state, 1, 1);
        lua.lua_sethook(state, api.check_deadline, lua.LUA_MASKCOUNT, 1000);
        defer lua.lua_sethook(state, null, 0, 0);
        try host.check_script(deadline);

        const status = lua.lua_pcallk(state, 0, 0, 1, 0, null);
        lua.lua_rotate(state, 1, -1);
        lua.lua_pop(state, 1);
        if (vm.timed_out or host.now() >= deadline)
            return error.ScriptTimeout;
        if (status != lua.LUA_OK)
            return error.LuaError;
    }

    /// Returns the Lua diagnostic while the error is on the stack.
    pub fn error_detail(vm: *const VM) ?[]const u8 {
        const state = vm.state orelse return null;
        if (lua.lua_gettop(state) == 0)
            return null;
        return value.read_string(state, -1) catch null;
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
            vm.session = null;
        }
        if (vm.client) |*client| {
            client.deinit();
            vm.client = null;
        }
    }
};

const Operation = enum {
    @"test.wait",
    @"test.wait_console",
    @"test.assert.console",
    @"test.assert.screen.contains",
    @"test.barrier",
    @"test.keymap",
    @"test.screen.capture",
    @"test.input.type",
    @"test.input.mouse.move",
    @"test.input.mouse.scroll",
    @"test.input.mouse.left",
    @"test.input.mouse.middle",
    @"test.input.mouse.right",
};

fn Test_API(comptime Host: type) type {
    return struct {
        fn configure(maybe_state: ?State) callconv(.c) c_int {
            const state = maybe_state.?;
            lua.lua_pushvalue(state, 1);
            lua.lua_rawsetp(state, lua.LUA_REGISTRYINDEX, &vm_key);

            _ = lua.lua_getglobal(state, "rpc");
            lua.lua_pushvalue(state, 2);
            lua.lua_setfield(state, -2, "target");
            lua.lua_pushvalue(state, 3);
            lua.lua_setfield(state, -2, "platform");
            lua.lua_pop(state, 1);

            _ = lua.lua_getglobal(state, "package");
            lua.lua_pushvalue(state, 4);
            _ = lua.lua_getfield(state, -2, "path");
            lua.lua_concat(state, 2);
            lua.lua_setfield(state, -2, "path");
            lua.lua_pop(state, 1);

            _ = lua.lua_getglobal(state, "os");
            lua.lua_pushcfunction(state, exit_error);
            lua.lua_setfield(state, -2, "exit");
            lua.lua_pop(state, 1);

            lua.lua_newtable(state);
            const test_table = lua.lua_absindex(state, -1);
            set(state, "wait", .@"test.wait");
            set(state, "wait_console", .@"test.wait_console");
            set(state, "barrier", .@"test.barrier");
            set(state, "keymap", .@"test.keymap");

            lua.lua_newtable(state);
            set(state, "capture", .@"test.screen.capture");
            lua.lua_setfield(state, test_table, "screen");

            lua.lua_newtable(state);
            set(state, "console", .@"test.assert.console");
            lua.lua_newtable(state);
            set(state, "contains", .@"test.assert.screen.contains");
            lua.lua_setfield(state, -2, "screen");
            lua.lua_setfield(state, test_table, "assert");

            lua.lua_newtable(state);
            const input_table = lua.lua_absindex(state, -1);
            set(state, "type", .@"test.input.type");

            lua.lua_newtable(state);
            set(state, "move", .@"test.input.mouse.move");
            set(state, "scroll", .@"test.input.mouse.scroll");
            set(state, "left", .@"test.input.mouse.left");
            set(state, "lmb", .@"test.input.mouse.left");
            set(state, "middle", .@"test.input.mouse.middle");
            set(state, "mmb", .@"test.input.mouse.middle");
            set(state, "right", .@"test.input.mouse.right");
            set(state, "rmb", .@"test.input.mouse.right");
            lua.lua_pushvalue(state, -1);
            lua.lua_setfield(state, test_table, "mouse");
            lua.lua_setfield(state, input_table, "mouse");
            lua.lua_setfield(state, test_table, "input");
            lua.lua_setglobal(state, "test");
            return 0;
        }

        fn check_deadline(maybe_state: ?State, _: [*c]lua.lua_Debug) callconv(.c) void {
            const state = maybe_state.?;
            const vm = get_vm(state);
            const host: *Host = @ptrCast(@alignCast(vm.host.?));
            if (host.now() >= vm.deadline_ms) {
                vm.timed_out = true;
                // Keep interrupting Lua if a protected call catches the timeout.
                lua.lua_sethook(state, check_deadline, lua.LUA_MASKCOUNT, 1);
                _ = lua.luaL_error(state, "testsuite script deadline expired");
            }
        }

        fn set(state: State, name: [:0]const u8, comptime operation: Operation) void {
            lua.lua_pushcfunction(state, Callback(operation).call);
            lua.lua_setfield(state, -2, name);
        }

        fn Callback(comptime operation: Operation) type {
            return struct {
                fn call(maybe_state: ?State) callconv(.c) c_int {
                    const state = maybe_state.?;
                    const vm = get_vm(state);
                    const host: *Host = @ptrCast(@alignCast(vm.host orelse
                        return lua.luaL_error(state, "test script is no longer running")));
                    return invoke(operation, state, host, vm.deadline_ms) catch |err|
                        raise(state, operation, err);
                }
            };
        }

        fn invoke(comptime operation: Operation, state: State, host: *Host, deadline: i64) !c_int {
            try host.check_script(deadline);
            const count = lua.lua_gettop(state);
            switch (operation) {
                .@"test.wait" => {
                    try expect_arguments(count, 1);
                    const text = try value.read_string(state, 1);
                    if (try duration.Duration.parse_literal(text)) |delay| {
                        try host.delay(delay.milliseconds(), deadline);
                    } else {
                        try host.wait_from_cursor(text, deadline);
                    }
                },
                .@"test.wait_console" => {
                    try expect_arguments(count, 1);
                    try host.wait_from_cursor(try value.read_string(state, 1), deadline);
                },
                .@"test.assert.console" => {
                    try expect_arguments(count, 1);
                    try host.assert_console(try value.read_string(state, 1));
                },
                .@"test.barrier" => {
                    try expect_arguments(count, 0);
                    try host.barrier();
                },
                .@"test.keymap" => {
                    try expect_arguments(count, 1);
                    try host.set_keymap(try value.read_string(state, 1));
                },
                .@"test.screen.capture" => {
                    try expect_arguments(count, 1);
                    try host.capture_screen(try value.read_string(state, 1), deadline);
                },
                .@"test.assert.screen.contains" => {
                    try expect_arguments(count, 1);
                    const match = try host.assert_screen_contains(get_vm(state).script_dir, try value.read_string(state, 1), deadline);
                    value.push(state, match.x);
                    value.push(state, match.y);
                    return 2;
                },
                .@"test.input.type" => {
                    if (count == 0)
                        return error.InvalidArgumentCount;

                    const inputs = try host.allocator.alloc(input.Type_Input, @intCast(count));
                    defer host.allocator.free(inputs);
                    for (inputs, 1..) |*item, index| {
                        const argument: c_int = @intCast(index);
                        if (lua.lua_type(state, argument) == lua.LUA_TSTRING) {
                            item.* = .{ .text = try value.read_string(state, argument) };
                        } else {
                            item.* = .{ .key = try value.read(abi.KeyUsageCode, state, argument) };
                        }
                    }
                    try host.type_inputs(inputs, deadline);
                },
                .@"test.input.mouse.move" => {
                    try expect_arguments(count, 3);
                    const delta: input.Delta = .{ .x = try value.read(i32, state, 1), .y = try value.read(i32, state, 2) };
                    const delay = try duration.Duration.parse(try value.read_string(state, 3));
                    try host.move(delta, delay.milliseconds(), deadline);
                },
                .@"test.input.mouse.scroll" => {
                    const delta: input.Delta = switch (count) {
                        1 => .{ .x = 0, .y = try value.read(i32, state, 1) },
                        2 => .{ .x = try value.read(i32, state, 1), .y = try value.read(i32, state, 2) },
                        else => return error.InvalidArgumentCount,
                    };
                    try host.scroll(delta, deadline);
                },
                .@"test.input.mouse.left", .@"test.input.mouse.middle", .@"test.input.mouse.right" => {
                    try expect_arguments(count, 1);
                    const text = try value.read_string(state, 1);
                    const pressed = std.meta.stringToEnum(enum { down, up }, text) orelse return error.ExpectedButtonState;
                    const button: input.Button = switch (operation) {
                        .@"test.input.mouse.left" => .left,
                        .@"test.input.mouse.middle" => .middle,
                        .@"test.input.mouse.right" => .right,
                        else => unreachable,
                    };
                    try host.button(button, pressed == .down, deadline);
                },
            }
            return 0;
        }
    };
}

fn get_vm(state: State) *VM {
    _ = lua.lua_rawgetp(state, lua.LUA_REGISTRYINDEX, &vm_key);
    const vm: *VM = @ptrCast(@alignCast(lua.lua_touserdata(state, -1).?));
    lua.lua_pop(state, 1);
    return vm;
}

fn exit_error(maybe_state: ?State) callconv(.c) c_int {
    return lua.luaL_error(maybe_state.?, "os.exit cannot exit a testsuite script");
}

fn traceback(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const text = lua.lua_tolstring(state, 1, null);
    const message: [*c]const u8 = if (text != null) text else "Lua raised a non-string error";
    lua.luaL_traceback(state, state, message, 1);
    return 1;
}

fn expect_arguments(actual: c_int, expected: c_int) !void {
    if (actual != expected)
        return error.InvalidArgumentCount;
}

fn raise(state: State, operation: Operation, err: anyerror) c_int {
    lua.luaL_where(state, 1);
    var buffer: [1024]u8 = undefined;
    const message = switch (err) {
        error.ConsoleTimeout, error.ConsoleAssertionFailed => std.fmt.bufPrint(&buffer, "{s}: {t} looking for \"{f}\"", .{
            @tagName(operation), err, std.zig.fmtString(value.read_string(state, 1) catch ""),
        }) catch @errorName(err),
        else => switch (operation) {
            .@"test.screen.capture", .@"test.assert.screen.contains" => std.fmt.bufPrint(&buffer, "{s}: {t} for \"{f}\"", .{
                @tagName(operation), err, std.zig.fmtString(value.read_string(state, 1) catch ""),
            }) catch @errorName(err),
            else => std.fmt.bufPrint(&buffer, "{s}: {t}", .{ @tagName(operation), err }) catch unreachable,
        },
    };
    value.push_string(state, message);
    lua.lua_concat(state, 2);
    return lua.lua_error(state);
}
