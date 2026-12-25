const std = @import("std");
const lua = @import("lua");
const rpc = @import("client");
const enum_value = @import("lua_enum.zig");
const buffer = @import("lua_buffer.zig");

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
    borrowed: []*buffer.Allocation,
};

const Pending = struct {
    future: *Future,
    reference: c_int,
};

/// Owns the Lua RPC bindings and the outstanding schedules for one connection.
pub const Session = struct {
    client: *rpc.Client,
    pending: std.AutoHashMapUnmanaged(u32, Pending) = .empty,
    allocations: std.DoublyLinkedList = .{},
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
            session.cancel_pending(state);
            session.release_buffers(state, true);
            client.progress_timeout_ms = timeout;
            client.deadline_ms = previous_deadline;
        }

        // Closing the VM runs the userdata finalizers while the client allocator is live.
        session.transport_error = error.SessionClosing;
        lua.lua_close(state);
        session.pending.deinit(client.allocator);
        while (session.allocations.popFirst()) |node| {
            const owner: *buffer.Allocation = @fieldParentPtr("node", node);
            client.allocator.destroy(owner);
        }
    }

    fn cancel_pending(session: *Session, state: State) void {
        session.drain_completions(state);
        const client = session.client;
        const ids = client.allocator.alloc(u32, session.pending.count()) catch return;
        defer client.allocator.free(ids);
        var iter = session.pending.keyIterator();
        for (ids) |*id| {
            id.* = iter.next().?.*;
        }
        for (ids) |id| {
            if (!session.pending.contains(id))
                continue;

            _ = session.cancel_pending_arc(state, id) catch break;
        }
    }

    fn release_buffers(session: *Session, state: State, all: bool) void {
        if (session.transport_error != null)
            return;

        var next = session.allocations.first;
        while (next) |node| {
            next = node.next;
            const owner: *buffer.Allocation = @fieldParentPtr("node", node);
            if (owner.pins != 0 or (!all and !owner.collected))
                continue;

            if (owner.address) |address| {
                _ = session.client.free(address) catch |err| {
                    session.transport_error = err;
                    break;
                };
                owner.address = null;
            }
            if (owner.collected) {
                session.allocations.remove(node);
                session.client.allocator.destroy(owner);
            }
        }
        session.drain_completions(state);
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

        _ = lua.luaL_newmetatable(state, buffer.metatable);
        set_function(state, "__gc", buffer.collect);
        session.push_callback(state, Callback("rpc.Buffer", buffer_index).call);
        lua.lua_setfield(state, -2, "__index");
        session.push_callback(state, Callback("rpc.Buffer", buffer_new_index).call);
        lua.lua_setfield(state, -2, "__newindex");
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
            value.register_scalar(state, entry.Enum, entry);
            lua.lua_settop(state, root);
        }
        inline for (rpc.abi.lua_resources) |entry| {
            push_type_table(state, root, entry.path);
            value.register_scalar(state, entry.Native, entry);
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
        inline for (rpc.abi.lua_scalars) |entry| {
            lua.lua_newtable(state);
            value.register_scalar(state, entry.Native, entry);
            lua.lua_setfield(state, -2, entry.path);
        }
        inline for (comptime std.meta.tags(Memory).*) |operation| {
            const Binding = Memory_Binding(operation);
            session.push_callback(state, Callback(Binding.path, Binding.invoke).call);
            lua.lua_setfield(state, -2, @tagName(operation));
        }
        set_function(state, "sizeOf", value.size_of);
        set_function(state, "alignOf", value.align_of);
        session.push_callback(state, Callback("rpc.Buffer", buffer_create).call);
        lua.lua_setfield(state, -2, "Buffer");
        session.push_callback(state, Callback("rpc.slice", buffer_slice).call);
        lua.lua_setfield(state, -2, "slice");
        session.push_callback(state, Callback("rpc.memset", buffer_assign).call);
        lua.lua_setfield(state, -2, "memset");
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

    fn prepare_connection(session: *Session, state: State) !void {
        try session.require_connection();
        session.release_buffers(state, false);
        try session.require_connection();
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
        const future = entry.value.future;
        future.outcome = outcome;
        unpin(future.borrowed);
        future.borrowed = &.{};
        lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, entry.value.reference);
        return true;
    }

    fn cancel_pending_arc(session: *Session, state: State, id: u32) !Status {
        const status = session.client.cancel(id) catch |err| return session.transport_failed(err);
        session.drain_completions(state);
        const Cancel_Error = rpc.abi.Call.overlapped_cancel.Error_Code;
        switch (@backingInt(status)) {
            @backingInt(Status.success) => {
                _ = session.retire(state, id, .cancelled);
            },
            @backingInt(Cancel_Error.Unscheduled) => {
                _ = session.retire(state, id, .{ .cancel_error = status });
            },
            else => {},
        }
        return status;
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
    borrowed: *std.ArrayList(*buffer.Allocation),

    fn pin(invocation: Invocation, view: buffer.View) !void {
        const owner = view.owner orelse return error.BufferReleased;
        try invocation.borrowed.append(invocation.allocator, owner);
        owner.pins += 1;
    }
};

fn unpin(borrowed: []const *buffer.Allocation) void {
    for (borrowed) |owner| {
        owner.pins -= 1;
    }
}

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
    var borrowed: std.ArrayList(*buffer.Allocation) = .empty;
    defer unpin(borrowed.items);
    var invocation: Invocation = .{ .session = session, .allocator = arena.allocator(), .borrowed = &borrowed };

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

            const request = read_request(Call, invocation, state);
            try session.prepare_connection(state);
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
            const request = read_request(ARC, invocation, state);
            try session.prepare_connection(state);
            const borrowed = invocation.borrowed.items;
            const size = @sizeOf(Future) + borrowed.len * @sizeOf(*buffer.Allocation);
            const future: *Future = @ptrCast(@alignCast(lua.lua_newuserdatauv(state, size, 0).?));
            future.* = .{ .session = session, .result = &result_codec, .borrowed = &.{} };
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
                    const owners: [*]*buffer.Allocation = @ptrCast(@as([*]Future, @ptrCast(future)) + 1);
                    future.borrowed = owners[0..borrowed.len];
                    @memcpy(future.borrowed, borrowed);
                    for (future.borrowed) |owner| {
                        owner.pins += 1;
                    }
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

fn read_request(comptime Codec: type, invocation: *const Invocation, state: State) Codec.Request {
    var request: Codec.Request = undefined;
    const names = comptime std.meta.fieldNames(Codec.Request);
    const named = lua.lua_gettop(state) == 1 and lua.lua_istable(state, 1) and uses_named_arguments(Codec.Request, state);
    if (named) {
        check_named_arguments(state, Codec.lua_path, names);
    } else {
        check_arg_count(state, Codec.lua_path, names.len);
    }

    inline for (names, Codec.argument_types, Codec.lua_nullable, Codec.lua_buffers, 1..) |name, T, nullable, expected, index| {
        const Field = @FieldType(Codec.Request, name);
        const argument_index: c_int = if (named) argument: {
            value.push_string(state, name);
            _ = lua.lua_rawget(state, 1);
            if (!nullable and lua.lua_isnil(state, -1)) {
                raise(state, "{s}: missing named argument '{s}'", .{ Codec.lua_path, name });
            }
            break :argument lua.lua_gettop(state);
        } else @intCast(index);
        @field(request, name) = read_argument(Field, T, expected, nullable, invocation, state, argument_index) catch |err| {
            if (named) {
                raise(state, "{s}: argument '{s}': {s}", .{ Codec.lua_path, name, @errorName(err) });
            }
            raise_argument(state, Codec.lua_path, index, err);
        };
        if (named) {
            lua.lua_pop(state, 1);
        }
    }
    return request;
}

fn uses_named_arguments(comptime Request: type, state: State) bool {
    const names = comptime std.meta.fieldNames(Request);
    if (names.len != 1)
        return true;

    switch (@typeInfo(@FieldType(Request, names[0]))) {
        .@"struct", .@"union", .array => {},
        else => return true,
    }

    // A lone table can already be a positional slice or aggregate. Require
    // exactly the argument's name as the wrapper key in this case.
    defer lua.lua_settop(state, 1);
    lua.lua_pushnil(state);
    if (lua.lua_next(state, 1) == 0)
        return false;
    const key = value.read_string(state, -2) catch return false;
    if (!std.mem.eql(u8, key, names[0]))
        return false;
    lua.lua_pop(state, 1);
    return lua.lua_next(state, 1) == 0;
}

fn check_named_arguments(state: State, operation: []const u8, names: []const []const u8) void {
    lua.lua_pushnil(state);
    while (lua.lua_next(state, 1) != 0) {
        const key = value.read_string(state, -2) catch
            raise(state, "{s}: named argument keys must be strings", .{operation});
        for (names) |name| {
            if (std.mem.eql(u8, key, name))
                break;
        } else {
            raise(state, "{s}: unknown named argument '{s}'", .{ operation, key });
        }
        lua.lua_pop(state, 1);
    }
}

fn read_argument(comptime Field: type, comptime T: type, comptime expected: anytype, comptime nullable: bool, invocation: *const Invocation, state: State, index: c_int) !Field {
    if (comptime @TypeOf(expected) != @TypeOf(null)) {
        if (buffer.at(state, index)) |view| {
            const reference = try view.reference(expected);
            try invocation.pin(view.*);
            if (comptime rpc.wire.is_inline_slice(Field))
                return .{ .reference = reference };
            if (Field == rpc.wire.Slice)
                return reference;
            return rpc.wire.address(Field, reference.address);
        }
    }

    if (Field == rpc.wire.Byte_String)
        return value.read_byte_string(state, index);
    if (comptime rpc.wire.is_inline_slice(Field))
        return value.read_inline_slice(T, invocation.allocator, state, index);
    if (nullable and lua.lua_isnil(state, index))
        return std.mem.zeroes(Field);
    return value.read_wire(T, state, index);
}

fn get_future(state: State, index: c_int) ?*Future {
    const ptr = lua.luaL_testudata(state, index, future_metatable) orelse return null;
    if (lua.lua_rawlen(state, index) < @sizeOf(Future))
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
        const Cancel_Error = rpc.abi.Call.overlapped_cancel.Error_Code;
        const status = try session.cancel_pending_arc(state, future.id);
        if (status != .success and status != @as(Status, @fromBackingInt(@intCast(@backingInt(Cancel_Error.Completed)))) and
            future.outcome != .completed)
        {
            raise_status(state, future.result.name, status, status_name(Cancel_Error));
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

fn buffer_create(state: State, invocation: *const Invocation) !c_int {
    const operation = "rpc.Buffer";
    const session = invocation.session;
    const argc = lua.lua_gettop(state);
    if (argc != 1 and argc != 2)
        return error.ExpectedTypeAndOptionalCount;

    const descriptor = value.type_at(state, 1) orelse return error.ExpectedABIType;
    const is_array = argc == 2;
    if (!is_array and !descriptor.is_aggregate)
        return error.ScalarBufferRequiresCount;

    const count = if (is_array) try value.read(u32, state, 2) else 1;
    const size = std.math.cast(u32, descriptor.codec.size * @as(u64, count)) orelse return error.BufferTooLarge;
    if (size == 0)
        return error.ExpectedNonemptyBuffer;

    try session.prepare_connection(state);
    const root = buffer.push(state, .{ .descriptor = descriptor, .count = count, .is_array = is_array }, null);
    const owner = try session.client.allocator.create(buffer.Allocation);
    owner.* = .{};
    session.allocations.append(&owner.node);
    root.owner = owner;

    const result = session.client.alloc(size, descriptor.alignment) catch |err| return session.transport_failed(err);
    const address = switch (result) {
        .ok => |address| address,
        .status => |status| {
            session.drain_completions(state);
            check_status(state, operation, status);
            unreachable;
        },
    };
    owner.address = address;
    try check_range(address, size);

    const zeros: [rpc.wire.downstream_limit - @sizeOf(u32)]u8 = @splat(0);
    var offset: u32 = 0;
    while (offset < size) {
        const len = @min(size - offset, zeros.len);
        const status = session.client.write(address + offset, zeros[0..len]) catch |err| return session.transport_failed(err);
        if (status != .success) {
            session.drain_completions(state);
            check_status(state, operation, status);
        }
        offset += len;
        session.drain_completions(state);
    }
    return 1;
}

fn buffer_slice(state: State, _: *const Invocation) !c_int {
    check_arg_count(state, "rpc.slice", 3);
    const view = (buffer.at(state, 1) orelse return error.ExpectedBuffer).*;
    const first = try view.position(state, 2);
    const last = try view.position(state, 3);
    if (last < first)
        return error.BufferOutOfBounds;

    _ = try view.address(0, view.byte_count());
    var slice = view;
    slice.is_root = false;
    slice.offset += @intCast((first - 1) * view.descriptor.codec.size);
    slice.count = last - first + 1;
    _ = buffer.push(state, slice, 1);
    return 1;
}

fn buffer_index(state: State, invocation: *const Invocation) !c_int {
    const view = (buffer.at(state, 1) orelse return error.ExpectedBuffer).*;
    const member = try buffer_member(view, state);
    const address = try view.address(member.offset, member.codec.size);
    if (view.is_array and view.descriptor.is_aggregate) {
        var object = view;
        object.offset += member.offset;
        object.is_array = false;
        object.is_root = false;
        object.count = 1;
        _ = buffer.push(state, object, 1);
    } else {
        try invocation.pin(view);
        const bytes = try invocation.allocator.alloc(u8, member.codec.size);
        var writer: std.Io.Writer = .fixed(bytes);
        try memory_read(invocation.session, state, "rpc.Buffer", address, @intCast(bytes.len), &writer);
        try member.codec.decode(state, writer.buffered());
    }
    return 1;
}

fn buffer_new_index(state: State, invocation: *const Invocation) !c_int {
    const view = (buffer.at(state, 1) orelse return error.ExpectedBuffer).*;
    const member = try buffer_member(view, state);
    const address = try view.address(member.offset, member.codec.size);
    try invocation.pin(view);
    const bytes = try invocation.allocator.alloc(u8, member.codec.size);
    if (member.packed_word) {
        var writer: std.Io.Writer = .fixed(bytes);
        try memory_read(invocation.session, state, "rpc.Buffer", address, @intCast(bytes.len), &writer);
    }
    try member.codec.encode(state, 3, bytes);
    try memory_write(invocation.session, state, "rpc.Buffer", address, bytes);
    return 0;
}

fn buffer_member(view: buffer.View, state: State) !value.Member {
    if (!view.is_array)
        return view.member(state, 2);

    const position = try view.position(state, 2);
    return .{
        .name = "",
        .offset = @intCast((position - 1) * view.descriptor.codec.size),
        .codec = view.descriptor.codec,
    };
}

fn buffer_assign(state: State, invocation: *const Invocation) !c_int {
    check_arg_count(state, "rpc.memset", 2);
    const view = (buffer.at(state, 1) orelse return error.ExpectedBuffer).*;
    const address = try view.address(0, view.byte_count());
    try invocation.pin(view);
    const bytes = try encode_assignment(state, invocation.allocator, view);
    try memory_write(invocation.session, state, "rpc.memset", address, bytes);
    return 0;
}

fn encode_assignment(state: State, allocator: std.mem.Allocator, view: buffer.View) ![]const u8 {
    if (view.is_array and std.mem.eql(u8, view.descriptor.name, "u8") and lua.lua_type(state, 2) == lua.LUA_TSTRING) {
        const bytes = try value.read_string(state, 2);
        if (bytes.len != view.count)
            return error.InvalidArrayLength;
        return bytes;
    }

    const codec = view.descriptor.codec;
    if (view.is_array) {
        try value.require_array(state, 2, view.count);
        const bytes = try allocator.alloc(u8, view.byte_count());
        for (0..view.count) |index| {
            _ = lua.lua_rawgeti(state, 2, @intCast(index + 1));
            try codec.encode(state, -1, bytes[index * codec.size ..][0..codec.size]);
            lua.lua_pop(state, 1);
        }
        return bytes;
    }

    const bytes = try allocator.alloc(u8, codec.size);
    try codec.encode(state, 2, bytes);
    return bytes;
}

fn memory_read(session: *Session, state: State, operation: []const u8, address: u32, size: u32, writer: *std.Io.Writer) !void {
    try session.prepare_connection(state);
    const status = session.client.read(address, size, writer) catch |err| return session.transport_failed(err);
    session.drain_completions(state);
    check_status(state, operation, status);
}

fn memory_write(session: *Session, state: State, operation: []const u8, address: u32, bytes: []const u8) !void {
    try session.prepare_connection(state);
    const status = session.client.write(address, bytes) catch |err| return session.transport_failed(err);
    session.drain_completions(state);
    check_status(state, operation, status);
}

fn memory_address(state: State, invocation: *const Invocation, comptime path: []const u8, size: usize) !u32 {
    if (buffer.at(state, 1)) |view| {
        const address = try view.address(0, size);
        try invocation.pin(view.*);
        return address;
    }
    const address = value.read(u32, state, 1) catch |err| raise_argument(state, path, 1, err);
    try check_range(address, size);
    return address;
}

const Memory = enum { alloc, free, write, read };

fn Memory_Binding(comptime operation: Memory) type {
    return struct {
        const path = "rpc." ++ @tagName(operation);

        fn invoke(state: State, invocation: *const Invocation) !c_int {
            const session = invocation.session;
            check_arg_count(state, path, if (operation == .free) 1 else 2);
            const client = session.client;

            switch (operation) {
                .alloc => {
                    const first = value.read(u32, state, 1) catch |err| raise_argument(state, path, 1, err);
                    const alignment = value.read(u32, state, 2) catch |err| raise_argument(state, path, 2, err);
                    if (first == 0)
                        raise_argument(state, path, 1, error.ExpectedNonzeroSize);
                    if (alignment == 0 or !std.math.isPowerOfTwo(alignment))
                        raise_argument(state, path, 2, error.InvalidAlignment);
                    try session.prepare_connection(state);
                    const result = client.alloc(first, alignment) catch |err| return session.transport_failed(err);
                    session.drain_completions(state);
                    switch (result) {
                        .status => |status| raise_status(state, path, status, status_name(void)),
                        .ok => |address| value.push(state, address),
                    }
                    return 1;
                },
                .free => {
                    const view = buffer.at(state, 1);
                    var owner: ?*buffer.Allocation = null;
                    if (view) |root| {
                        if (!root.is_root)
                            return error.ExpectedRootBuffer;
                        owner = root.owner orelse return error.BufferReleased;
                        if (owner.?.pins != 0)
                            return error.BufferInUse;
                    }
                    const address = if (owner) |allocation|
                        allocation.address orelse return error.BufferReleased
                    else
                        value.read(u32, state, 1) catch |err| raise_argument(state, path, 1, err);

                    try session.prepare_connection(state);
                    const status = client.free(address) catch |err| return session.transport_failed(err);
                    if (status == .success) {
                        if (owner) |allocation| {
                            allocation.address = null;
                        }
                    }
                    session.drain_completions(state);
                    check_status(state, path, status);
                    return 0;
                },
                .write => {
                    const bytes = value.read_string(state, 2) catch |err| raise_argument(state, path, 2, err);
                    const address = try memory_address(state, invocation, path, bytes.len);
                    try memory_write(session, state, path, address, bytes);
                    return 0;
                },
                .read => {
                    const size = value.read(u32, state, 2) catch |err| raise_argument(state, path, 2, err);
                    const address = try memory_address(state, invocation, path, size);
                    var output: std.Io.Writer.Allocating = .init(invocation.allocator);
                    try memory_read(session, state, path, address, size, &output.writer);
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
    var message: [512]u8 = undefined;
    value.push_string(state, std.fmt.bufPrint(&message, format, args) catch "RPC error");
    _ = lua.lua_error(state);
    unreachable;
}
