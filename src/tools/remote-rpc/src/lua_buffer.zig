//! Guest allocation ownership and typed Lua views into guest memory.

const std = @import("std");
const lua = @import("lua");
const value = @import("lua_value.zig");
const wire = @import("client").wire;

const State = *lua.lua_State;

/// Identifies managed buffer userdata in the Lua registry.
pub const metatable = "ashet.rpc.buffer";

/// A guest allocation tracked independently of the Lua objects that reference it.
pub const Allocation = struct {
    node: std.DoublyLinkedList.Node = .{},
    address: ?u32 = null,
    pins: usize = 0,
    collected: bool = false,
};

/// A typed range within an allocation. Child views retain their root in a Lua uservalue.
pub const View = struct {
    descriptor: *const value.Descriptor,
    owner: ?*Allocation = null,
    offset: u32 = 0,
    count: u32,
    is_array: bool,
    is_root: bool = true,

    /// Gets the byte size of a view whose extent has been checked at construction.
    pub fn byte_count(view: View) u32 {
        return @intCast(view.descriptor.codec.size * view.count);
    }

    /// Gets the guest address of an in-bounds range within a live view.
    pub fn address(view: View, offset: u32, length: usize) !u32 {
        const base = (view.owner orelse return error.BufferReleased).address orelse return error.BufferReleased;
        if (offset > view.byte_count() or length > view.byte_count() - offset)
            return error.BufferOutOfBounds;
        return std.math.add(u32, base + view.offset, offset);
    }

    /// Resolves an array index relative to this view.
    pub fn position(view: View, state: State, index: c_int) !u32 {
        const pos = try value.read(u32, state, index);
        if (!view.is_array or pos == 0 or pos > view.count)
            return error.BufferOutOfBounds;
        return pos;
    }

    /// Looks up a field of an object view.
    pub fn member(view: View, state: State, index: c_int) !value.Member {
        const name = try value.read_string(state, index);
        for (view.descriptor.members) |field| {
            if (std.mem.eql(u8, name, field.name))
                return field;
        }
        return error.UnknownField;
    }

    /// Makes a compatible guest pointer or slice without reading the allocation.
    pub fn reference(view: View, comptime expected: anytype) !wire.Slice {
        if (view.is_array != expected.is_array)
            return error.WrongBufferShape;
        if (expected.length != 0 and view.count != expected.length)
            return error.WrongBufferLength;
        if (expected.element.len != 0 and !std.mem.eql(u8, view.descriptor.name, expected.element))
            return error.WrongBufferType;

        const ptr = try view.address(0, view.byte_count());
        if (ptr % expected.alignment != 0)
            return error.MisalignedBuffer;
        return .{ .address = ptr, .count = view.count };
    }
};

/// Pushes new buffer userdata, retaining the root of a parent view if present.
pub fn push(state: State, view: View, parent: ?c_int) *View {
    const ptr: *View = @ptrCast(@alignCast(lua.lua_newuserdatauv(state, @sizeOf(View), 1).?));
    ptr.* = view;
    lua.luaL_setmetatable(state, metatable);
    if (parent) |index| {
        if (at(state, index).?.is_root) {
            lua.lua_pushvalue(state, index);
        } else {
            _ = lua.lua_getiuservalue(state, index, 1);
        }
        _ = lua.lua_setiuservalue(state, -2, 1);
    }
    return ptr;
}

/// Recognizes buffer userdata without coercing other Lua values.
pub fn at(state: State, index: c_int) ?*View {
    const ptr = lua.luaL_testudata(state, index, metatable) orelse return null;
    if (lua.lua_rawlen(state, index) != @sizeOf(View))
        return null;
    return @ptrCast(@alignCast(ptr));
}

/// Marks an unreachable root for release by the session.
pub fn collect(maybe_state: ?State) callconv(.c) c_int {
    const view = at(maybe_state.?, 1) orelse return 0;
    if (view.is_root) {
        if (view.owner) |owner| {
            owner.collected = true;
            view.owner = null;
        }
    }
    return 0;
}
