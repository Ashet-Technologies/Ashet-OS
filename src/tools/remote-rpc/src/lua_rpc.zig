const std = @import("std");
const lua = @import("lua");
const rpc = @import("client");
const enum_value = @import("lua_enum.zig");

/// The Lua C API used by the shared interpreter bindings.
pub const c = lua;

/// ABI value conversions used by the interpreter bindings.
pub const value = @import("lua_value.zig");

const State = *lua.lua_State;
const Status = rpc.wire.Status;
const future_metatable = "ashet.rpc.future";

const Outcome = union(enum) {
    pending,
    completed: rpc.Completion,
    cancelled,
    cancel_error: Status,
};

const ARC_Result = struct {
    name: [:0]const u8,
    decode: *const fn (State, []const u8) anyerror!c_int,
    error_name: *const fn (Status) ?[]const u8,
};

const Future = struct {
    session: *Session,
    id: u32 = undefined,
    result: *const ARC_Result,
    outcome: Outcome = .pending,
};

const Pending = struct {
    future: *Future,
    reference: c_int,
};

/// Owns the Lua RPC bindings and the outstanding schedules for one connection.
pub const Session = struct {
    client: *rpc.Client,
    pending: std.AutoHashMapUnmanaged(u32, Pending) = .empty,
    transport_error: ?anyerror = null,
    exit_status: ?u8 = null,

    /// Installs the standard Lua libraries and the generated Ashet namespace.
    pub fn install(session: *Session, state: State) c_int {
        lua.lua_pushcfunction(state, register);
        lua.lua_pushlightuserdata(state, session);
        return lua.lua_pcallk(state, 1, 0, 0, 0, null);
    }

    /// Attempts cancellation within the cleanup budget before closing the VM.
    pub fn deinit(session: *Session, state: State, cleanup_ms: i64) void {
        const client = session.client;
        if (session.transport_error == null) {
            const previous_deadline = client.deadline_ms;
            const deadline = std.Io.Clock.awake.now(client.io).toMilliseconds() +| cleanup_ms;
            client.deadline_ms = @min(previous_deadline orelse deadline, deadline);
            const timeout = client.progress_timeout_ms;
            client.progress_timeout_ms = @min(timeout, 250);
            var ids = session.pending.keyIterator();
            while (ids.next()) |id| {
                _ = client.cancel(id.*) catch break;
            }
            client.progress_timeout_ms = timeout;
            client.deadline_ms = previous_deadline;
        }

        // Closing the VM runs the userdata finalizers while the client allocator is live.
        session.transport_error = error.SessionClosing;
        lua.lua_close(state);
        session.pending.deinit(client.allocator);
    }

    fn register(maybe_state: ?State) callconv(.c) c_int {
        const state = maybe_state.?;
        const session: *Session = @ptrCast(@alignCast(lua.lua_touserdata(state, 1).?));
        lua.luaL_openlibs(state);
        _ = lua.lua_getglobal(state, "os");
        session.push_callback(state, Callback("os.exit", request_exit).call);
        lua.lua_setfield(state, -2, "exit");
        lua.lua_pop(state, 1);

        _ = lua.luaL_newmetatable(state, future_metatable);
        set_function(state, "__gc", future_gc);
        set_function(state, "__index", future_index);
        lua.lua_pushboolean(state, 0);
        lua.lua_setfield(state, -2, "__metatable");
        lua.lua_pop(state, 1);
        enum_value.install(state);
        value.install_aggregates(state);

        lua.lua_newtable(state);
        const root = lua.lua_absindex(state, -1);
        inline for (rpc.abi.lua_calls) |Call| {
            if (Call == rpc.abi.Call.overlapped_schedule or Call == rpc.abi.Call.overlapped_cancel)
                continue;

            const namespace = open_path(state, root, Call.lua_path);
            session.push_callback(state, Callback(Call.lua_path, Call_Binding(Call).invoke).call);
            lua.lua_rawset(state, namespace);
            lua.lua_settop(state, root);
        }
        inline for (rpc.abi.lua_arcs) |ARC| {
            const namespace = open_path(state, root, ARC.lua_path);
            lua.lua_newtable(state);
            session.push_callback(state, Callback(ARC.lua_path, ARC_Binding(ARC).schedule).call);
            lua.lua_setfield(state, -2, "schedule");
            lua.lua_newtable(state);
            session.push_callback(state, Callback(ARC.lua_path, ARC_Binding(ARC).call_and_wait).call);
            lua.lua_setfield(state, -2, "__call");
            _ = lua.lua_setmetatable(state, -2);
            lua.lua_rawset(state, namespace);
            lua.lua_settop(state, root);
        }
        inline for (rpc.abi.lua_enums) |entry| {
            push_type_table(state, root, entry.path);
            enum_value.register_type(state, entry);
            lua.lua_settop(state, root);
        }
        inline for (rpc.abi.lua_aggregates) |entry| {
            push_type_table(state, root, entry.path);
            value.register_aggregate(state, entry);
            lua.lua_settop(state, root);
        }

        session.push_callback(state, Callback("ashet.select", select_future).call);
        lua.lua_setfield(state, root, "select");
        lua.lua_setglobal(state, "ashet");

        lua.lua_newtable(state);
        inline for (comptime std.meta.tags(Memory).*) |operation| {
            const Binding = Memory_Binding(operation);
            session.push_callback(state, Callback(Binding.path, Binding.invoke).call);
            lua.lua_setfield(state, -2, @tagName(operation));
        }
        set_function(state, "sizeOf", value.size_of);
        set_function(state, "alignOf", value.align_of);
        lua.lua_setglobal(state, "rpc");
        return 0;
    }

    fn push_callback(session: *Session, state: State, callback: lua.lua_CFunction) void {
        lua.lua_pushlightuserdata(state, session);
        lua.lua_pushcclosure(state, callback, 1);
    }

    fn require_connection(session: *Session) !void {
        if (session.exit_status != null)
            return error.SessionClosing;
        if (session.transport_error) |err|
            return err;
    }

    fn transport_failed(session: *Session, err: anyerror) anyerror {
        session.transport_error = err;
        return err;
    }

    fn route_completion(session: *Session, state: State, completion: rpc.Completion) void {
        if (!session.retire(state, completion.id, .{ .completed = completion })) {
            completion.deinit(session.client.allocator);
        }
    }

    fn drain_completions(session: *Session, state: State) void {
        while (session.client.take_queued_completion()) |completion| {
            session.route_completion(state, completion);
        }
    }

    fn receive_completion(session: *Session, state: State) !void {
        try session.require_connection();
        const completion = session.client.next_completion() catch |err|
            return session.transport_failed(err);
        session.route_completion(state, completion);
    }

    fn retire(session: *Session, state: State, id: u32, outcome: Outcome) bool {
        const entry = session.pending.fetchRemove(id) orelse return false;
        entry.value.future.outcome = outcome;
        lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, entry.value.reference);
        return true;
    }
};

fn request_exit(state: State, invocation: *const Invocation) !c_int {
    const code: u8 = switch (lua.lua_type(state, 1)) {
        lua.LUA_TNONE, lua.LUA_TNIL => 0,
        lua.LUA_TBOOLEAN => @intFromBool(lua.lua_toboolean(state, 1) == 0),
        else => try value.read(u8, state, 1),
    };
    // Let the outer interpreter close the connection and cancel outstanding ARCs.
    invocation.session.exit_status = code;
    lua.lua_pushlightuserdata(state, invocation.session);
    return lua.lua_error(state);
}

const Invocation = struct {
    session: *Session,
    allocator: std.mem.Allocator,
};

fn Callback(
    comptime operation: []const u8,
    comptime invoke: fn (State, *const Invocation) anyerror!c_int,
) type {
    return struct {
        fn call(maybe_state: ?State) callconv(.c) c_int {
            return protect(maybe_state.?, inner, false);
        }

        fn bound(maybe_state: ?State) callconv(.c) c_int {
            return protect(maybe_state.?, inner, true);
        }

        fn inner(maybe_state: ?State) callconv(.c) c_int {
            const state = maybe_state.?;
            const invocation: *const Invocation = @ptrCast(@alignCast(lua.lua_touserdata(state, 1).?));
            lua.lua_remove(state, 1);
            return invoke(state, invocation) catch |err| raise(state, "{s}: {s}", .{ operation, @errorName(err) });
        }
    };
}

fn protect(state: State, inner: lua.lua_CFunction, bound: bool) c_int {
    const session: *Session = @ptrCast(@alignCast(lua.lua_touserdata(state, lua.lua_upvalueindex(1)).?));
    const status = protected_invoke(state, session, inner, bound);
    return if (status == lua.LUA_OK) lua.lua_gettop(state) else lua.lua_error(state);
}

fn protected_invoke(state: State, session: *Session, inner: lua.lua_CFunction, bound: bool) c_int {
    const arg_count = lua.lua_gettop(state);
    lua.luaL_checkstack(state, 3, null);

    // Lua can longjmp from allocation and type errors. The arena owner lives outside that boundary.
    var arena = std.heap.ArenaAllocator.init(session.client.allocator);
    defer arena.deinit();
    var invocation: Invocation = .{ .session = session, .allocator = arena.allocator() };

    lua.lua_pushcfunction(state, inner);
    lua.lua_insert(state, 1);
    lua.lua_pushlightuserdata(state, &invocation);
    lua.lua_insert(state, 2);
    if (bound) {
        lua.lua_pushvalue(state, lua.lua_upvalueindex(2));
        lua.lua_insert(state, 3);
    }
    return lua.lua_pcallk(state, arg_count + 1 + @as(c_int, @intFromBool(bound)), lua.LUA_MULTRET, 0, 0, null);
}

fn open_path(state: State, root: c_int, path: []const u8) c_int {
    var namespace = root;
    var parts = std.mem.splitScalar(u8, path["ashet.".len..], '.');
    while (parts.next()) |part| {
        value.push_string(state, part);
        if (parts.peek() == null)
            return namespace;

        _ = lua.lua_rawget(state, namespace);
        if (lua.lua_isnil(state, -1)) {
            lua.lua_pop(state, 1);
            lua.lua_newtable(state);
            value.push_string(state, part);
            lua.lua_pushvalue(state, -2);
            lua.lua_rawset(state, namespace);
        }
        namespace = lua.lua_absindex(state, -1);
    }
    unreachable;
}

fn push_type_table(state: State, root: c_int, path: []const u8) void {
    const namespace = open_path(state, root, path);
    lua.lua_pushvalue(state, -1);
    _ = lua.lua_rawget(state, namespace);
    if (lua.lua_isnil(state, -1)) {
        lua.lua_pop(state, 1);
        lua.lua_newtable(state);
        lua.lua_pushvalue(state, -2);
        lua.lua_pushvalue(state, -2);
        lua.lua_rawset(state, namespace);
    }
}

fn set_function(state: State, name: [:0]const u8, callback: lua.lua_CFunction) void {
    lua.lua_pushcfunction(state, callback);
    lua.lua_setfield(state, -2, name.ptr);
}

fn Call_Binding(comptime Call: type) type {
    return struct {
        fn invoke(state: State, invocation: *const Invocation) !c_int {
            const session = invocation.session;
            if (comptime !Call.lua_supported) {
                raise_status(state, Call.lua_path, .unsupported, status_name(Call.Error_Code));
            }

            const request = read_request(Call, invocation.allocator, state);
            try session.require_connection();
            const result = session.client.call(Call, request) catch |err| switch (err) {
                error.RequestTooLarge => return err,
                else => return session.transport_failed(err),
            };
            session.drain_completions(state);
            switch (result) {
                .status => |status| raise_status(state, Call.lua_path, status, status_name(Call.Error_Code)),
                .ok => |output| {
                    if (Call.Response == void)
                        return 0;
                    value.push_wire(Call.Lua_Result, state, output);
                    return 1;
                },
            }
        }
    };
}

fn ARC_Binding(comptime ARC: type) type {
    return struct {
        const result_codec: ARC_Result = .{
            .name = ARC.lua_path,
            .decode = decode,
            .error_name = status_name(ARC.Native.ErrorCode),
        };

        fn start(state: State, invocation: *const Invocation) !*Future {
            const session = invocation.session;
            if (comptime !ARC.lua_supported) {
                raise_status(state, ARC.lua_path, .unsupported, status_name(ARC.Native.ErrorCode));
            }
            const request = read_request(ARC, invocation.allocator, state);
            try session.require_connection();
            const future: *Future = @ptrCast(@alignCast(lua.lua_newuserdatauv(state, @sizeOf(Future), 0).?));
            future.* = .{ .session = session, .result = &result_codec };
            lua.luaL_setmetatable(state, future_metatable);
            lua.lua_pushvalue(state, -1);
            const reference = lua.luaL_ref(state, lua.LUA_REGISTRYINDEX);

            session.pending.ensureUnusedCapacity(session.client.allocator, 1) catch |err| {
                lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, reference);
                return err;
            };
            const result = session.client.schedule(ARC, request) catch |err| {
                lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, reference);
                return switch (err) {
                    error.RequestTooLarge => err,
                    else => session.transport_failed(err),
                };
            };
            switch (result) {
                .status => |status| {
                    lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, reference);
                    session.drain_completions(state);
                    raise_status(state, ARC.lua_path, status, status_name(rpc.abi.Call.overlapped_schedule.Error_Code));
                },
                .ok => |id| {
                    future.id = id;
                    session.pending.putAssumeCapacityNoClobber(id, .{ .future = future, .reference = reference });
                    session.drain_completions(state);
                    return future;
                },
            }
        }

        fn schedule(state: State, invocation: *const Invocation) !c_int {
            _ = try start(state, invocation);
            return 1;
        }

        fn call_and_wait(state: State, invocation: *const Invocation) !c_int {
            lua.lua_remove(state, 1);
            const future = try start(state, invocation);
            return wait_for_future(state, future);
        }

        fn decode(state: State, payload: []const u8) !c_int {
            const output = try ARC.decode(payload);
            const fields = comptime std.meta.fieldNames(ARC.Response);
            lua.luaL_checkstack(state, @intCast(fields.len), null);
            inline for (fields) |field| {
                value.push(state, @field(output, field));
            }
            return @intCast(fields.len);
        }
    };
}

fn read_request(comptime Codec: type, allocator: std.mem.Allocator, state: State) Codec.Request {
    var request: Codec.Request = undefined;
    const types = Codec.argument_types;
    check_arg_count(state, Codec.lua_path, types.len);
    inline for (comptime std.meta.fieldNames(Codec.Request), types, Codec.lua_nullable, 1..) |name, T, nullable, index| {
        const Field = @FieldType(Codec.Request, name);
        @field(request, name) = if (Field == rpc.wire.Byte_String)
            value.read_byte_string(state, index) catch |err| raise_argument(state, Codec.lua_path, index, err)
        else if (comptime rpc.wire.is_inline_slice(Field))
            value.read_inline_slice(T, allocator, state, index) catch |err| raise_argument(state, Codec.lua_path, index, err)
        else if (nullable and lua.lua_isnil(state, index))
            std.mem.zeroes(Field)
        else
            value.read_wire(T, state, index) catch |err| raise_argument(state, Codec.lua_path, index, err);
    }
    return request;
}

fn get_future(state: State, index: c_int) ?*Future {
    const ptr = lua.luaL_testudata(state, index, future_metatable) orelse return null;
    if (lua.lua_rawlen(state, index) != @sizeOf(Future))
        return null;
    return @ptrCast(@alignCast(ptr));
}

fn future_gc(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    if (get_future(state, 1)) |future| {
        if (future.outcome == .completed) {
            future.outcome.completed.deinit(future.session.client.allocator);
            future.outcome = .cancelled;
        }
    }
    return 0;
}

fn future_index(maybe_state: ?State) callconv(.c) c_int {
    const state = maybe_state.?;
    const future = get_future(state, 1) orelse return 0;
    const field = value.read_string(state, 2) catch return 0;
    const callback: lua.lua_CFunction = if (std.mem.eql(u8, field, "await"))
        Callback("future.await", await_future).bound
    else if (std.mem.eql(u8, field, "cancel"))
        Callback("future.cancel", cancel_future).bound
    else
        return 0;
    lua.lua_pushlightuserdata(state, future.session);
    lua.lua_pushvalue(state, 1);
    lua.lua_pushcclosure(state, callback, 2);
    return 1;
}

fn await_future(state: State, _: *const Invocation) !c_int {
    const future = get_future(state, 1) orelse return error.ExpectedFuture;
    if (lua.lua_gettop(state) != 1)
        return error.UnexpectedArgument;
    return wait_for_future(state, future);
}

fn wait_for_future(state: State, future: *Future) !c_int {
    const session = future.session;
    session.drain_completions(state);
    while (future.outcome == .pending) {
        session.receive_completion(state) catch |err|
            raise(state, "{s}: {s}", .{ future.result.name, @errorName(err) });
    }
    switch (future.outcome) {
        .completed => |completion| {
            if (completion.status != .success) {
                raise_status(state, future.result.name, completion.status, future.result.error_name);
            }
            return future.result.decode(state, completion.payload) catch |err|
                raise(state, "{s}: {s}", .{ future.result.name, @errorName(err) });
        },
        .cancelled => raise(state, "{s}: Cancelled", .{future.result.name}),
        .cancel_error => |status| raise_status(state, future.result.name, status, status_name(rpc.abi.Call.overlapped_cancel.Error_Code)),
        .pending => unreachable,
    }
}

fn cancel_future(state: State, _: *const Invocation) !c_int {
    const future = get_future(state, 1) orelse return error.ExpectedFuture;
    if (lua.lua_gettop(state) != 1)
        return error.UnexpectedArgument;

    const session = future.session;
    session.drain_completions(state);
    if (future.outcome == .pending) {
        try session.require_connection();
        const status = session.client.cancel(future.id) catch |err|
            return session.transport_failed(err);
        session.drain_completions(state);

        const Cancel_Error = rpc.abi.Call.overlapped_cancel.Error_Code;
        if (status == .success) {
            _ = session.retire(state, future.id, .cancelled);
        } else if (future.outcome == .pending) {
            switch (@backingInt(status)) {
                @backingInt(Cancel_Error.Completed) => {},
                @backingInt(Cancel_Error.Unscheduled) => {
                    _ = session.retire(state, future.id, .{ .cancel_error = status });
                    raise_status(state, future.result.name, status, status_name(Cancel_Error));
                },
                else => raise_status(state, future.result.name, status, status_name(Cancel_Error)),
            }
        }
    }
    lua.lua_pushboolean(state, @intFromBool(future.outcome == .cancelled));
    return 1;
}

fn select_future(state: State, invocation: *const Invocation) !c_int {
    const session = invocation.session;
    const count = lua.lua_gettop(state);
    if (count == 0)
        return error.ExpectedFuture;
    const futures = try invocation.allocator.alloc(*Future, @intCast(count));
    for (futures, 1..) |*entry, index| {
        const future = get_future(state, @intCast(index)) orelse
            raise_argument(state, "ashet.select", index, error.ExpectedFuture);
        if (future.session != session)
            return error.ForeignFuture;
        entry.* = future;
    }

    session.drain_completions(state);
    while (true) {
        for (futures, 1..) |future, index| {
            if (future.outcome != .pending) {
                lua.lua_pushvalue(state, @intCast(index));
                return 1;
            }
        }
        try session.receive_completion(state);
    }
}

const Memory = enum { alloc, free, write, read };

fn Memory_Binding(comptime operation: Memory) type {
    return struct {
        const path = "rpc." ++ @tagName(operation);

        fn invoke(state: State, invocation: *const Invocation) !c_int {
            const session = invocation.session;
            check_arg_count(state, path, if (operation == .free) 1 else 2);
            const first = value.read(u32, state, 1) catch |err| raise_argument(state, path, 1, err);
            const client = session.client;

            switch (operation) {
                .alloc => {
                    const alignment = value.read(u32, state, 2) catch |err| raise_argument(state, path, 2, err);
                    if (first == 0)
                        raise_argument(state, path, 1, error.ExpectedNonzeroSize);
                    if (alignment == 0 or !std.math.isPowerOfTwo(alignment))
                        raise_argument(state, path, 2, error.InvalidAlignment);
                    try session.require_connection();
                    const result = client.alloc(first, alignment) catch |err| return session.transport_failed(err);
                    session.drain_completions(state);
                    switch (result) {
                        .status => |status| raise_status(state, path, status, status_name(void)),
                        .ok => |address| value.push(state, address),
                    }
                    return 1;
                },
                .free => {
                    try session.require_connection();
                    const status = client.free(first) catch |err| return session.transport_failed(err);
                    session.drain_completions(state);
                    check_status(state, path, status);
                    return 0;
                },
                .write => {
                    const bytes = value.read_string(state, 2) catch |err| raise_argument(state, path, 2, err);
                    try check_range(first, bytes.len);
                    try session.require_connection();
                    const status = client.write(first, bytes) catch |err| return session.transport_failed(err);
                    session.drain_completions(state);
                    check_status(state, path, status);
                    return 0;
                },
                .read => {
                    const size = value.read(u32, state, 2) catch |err| raise_argument(state, path, 2, err);
                    try check_range(first, size);
                    try session.require_connection();
                    var output: std.Io.Writer.Allocating = .init(invocation.allocator);
                    const status = client.read(first, size, &output.writer) catch |err| return session.transport_failed(err);
                    session.drain_completions(state);
                    check_status(state, path, status);
                    value.push_string(state, output.written());
                    return 1;
                },
            }
        }
    };
}

fn check_range(address: u32, size: usize) !void {
    if (size > (@as(u64, 1) << 32) - address)
        return error.AddressOverflow;
}

fn check_arg_count(state: State, operation: []const u8, expected: usize) void {
    const count: usize = @intCast(lua.lua_gettop(state));
    if (count != expected) {
        raise(state, "{s}: expected {d} arguments, got {d}", .{ operation, expected, count });
    }
}

fn check_status(state: State, operation: []const u8, status: Status) void {
    if (status != .success) {
        raise_status(state, operation, status, status_name(void));
    }
}

fn status_name(comptime Error_Code: type) *const fn (Status) ?[]const u8 {
    return struct {
        fn lookup(status: Status) ?[]const u8 {
            const code = @backingInt(status);
            if (Error_Code != void and code <= std.math.maxInt(u16)) {
                if (std.enums.fromInt(Error_Code, @as(u16, @intCast(code)))) |known| {
                    return std.enums.tagName(Error_Code, known);
                }
            }
            return std.enums.tagName(Status, status);
        }
    }.lookup;
}

fn raise_status(state: State, operation: []const u8, status: Status, error_name: *const fn (Status) ?[]const u8) noreturn {
    raise(state, "{s}: {s} ({d})", .{ operation, error_name(status) orelse "unknown status", @backingInt(status) });
}

fn raise_argument(state: State, operation: []const u8, index: usize, err: anyerror) noreturn {
    raise(state, "{s}: argument {d}: {s}", .{ operation, index, @errorName(err) });
}

fn raise(state: State, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    value.push_string(state, std.fmt.bufPrint(&buffer, format, args) catch "RPC error");
    _ = lua.lua_error(state);
    unreachable;
}
