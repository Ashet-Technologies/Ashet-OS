const std = @import("std");
const model = @import("model.zig");

pub const Calculator = struct {
    allocator: std.mem.Allocator,
    types: []model.Type,
    structs: []const model.Struct,
    unions: []const model.Struct,
    enums: []const model.Enumeration,
    bitstructs: []const model.BitStruct,
    async_calls: []model.GenericCall,

    placements: []model.MemoryPlacement = &.{},
    states: []State = &.{},

    const Error = std.mem.Allocator.Error || error{ RecursiveAbiLayout, MissingAbiLayout, Overflow };
    const State = enum { pending, visiting, complete };

    pub fn compute(calc: *Calculator) Error![]const model.MemoryPlacement {
        calc.placements = try calc.allocator.alloc(model.MemoryPlacement, calc.types.len);
        errdefer calc.allocator.free(calc.placements);
        calc.states = try calc.allocator.alloc(State, calc.types.len);
        defer calc.allocator.free(calc.states);
        @memset(calc.states, .pending);

        for (0..calc.types.len) |index| _ = try calc.type_placement(.from_int(index));

        // Compute pointee alignment after storage layout so pointers can refer
        // to the struct that contains them.
        for (calc.types) |*abi_type| {
            if (abi_type.* != .ptr or abi_type.ptr.alignment != null) continue;
            abi_type.ptr.alignment = calc.placements[@backingInt(abi_type.ptr.child)].alignment;
        }

        if (calc.async_calls.len != 0) {
            const header: ?model.TypeIndex = for (calc.types, 0..) |abi_type, index| {
                if (abi_type != .@"struct") continue;
                const name = calc.structs[@backingInt(abi_type.@"struct")].full_qualified_name;
                if (name.len == 2 and std.mem.eql(u8, name[0], "overlapped") and std.mem.eql(u8, name[1], "ARC")) break .from_int(index);
            } else null;
            for (calc.async_calls) |*call| try calc.compute_async_layout(call, header);
        }

        return calc.placements;
    }

    fn type_placement(calc: *Calculator, id: model.TypeIndex) Error!model.MemoryPlacement {
        const index = @backingInt(id);
        switch (calc.states[index]) {
            .pending => calc.states[index] = .visiting,
            .visiting => return error.RecursiveAbiLayout,
            .complete => return calc.placements[index],
        }

        const placement: model.MemoryPlacement = switch (calc.types[index]) {
            .well_known => |standard| standard.abi_placement(),
            .uint, .int => |bits| .scalar(if (bits == 0) 0 else std.math.ceilPowerOfTwoAssert(u64, (@as(u64, bits) + 7) / 8)),
            .ptr => |ptr| .{
                .size = if (ptr.size == .slice) 2 * model.pointer_size else model.pointer_size,
                .alignment = model.pointer_size,
            },
            .resource, .fnptr => .scalar(model.pointer_size),
            .alias, .optional => |child| try calc.type_placement(child),
            .typedef => |definition| try calc.type_placement(definition.alias),
            .array => |arr| blk: {
                const child = try calc.type_placement(arr.child);
                break :blk model.MemoryPlacement{ .size = try std.math.mul(u64, arr.size, child.size), .alignment = child.alignment };
            },
            .@"enum" => |ref| calc.enums[@backingInt(ref)].backing_type.abi_placement(),
            .bitstruct => |ref| calc.bitstructs[@backingInt(ref)].backing_type.abi_placement(),
            .@"struct" => |ref| try calc.layout_fields(calc.structs[@backingInt(ref)].native_fields, false),
            .@"union" => |ref| try calc.layout_fields(calc.unions[@backingInt(ref)].native_fields, true),
            .external, .unknown_named_type, .unset_magic_type => return error.MissingAbiLayout,
        };
        calc.placements[index] = placement;
        calc.states[index] = .complete;
        return placement;
    }

    fn layout_fields(calc: *Calculator, fields: anytype, is_union: bool) Error!model.MemoryPlacement {
        var placement: model.MemoryPlacement = .{ .size = 0, .alignment = 1 };
        // The analyzer still owns the native fields and parameters during layout.
        for (@constCast(fields)) |*field| {
            const field_placement = try calc.type_placement(field.type);
            field.offset = try append_field(&placement, field_placement, is_union);
        }
        placement.size = try aligned_size(placement);
        return placement;
    }

    fn compute_async_layout(calc: *Calculator, call: *model.GenericCall, header: ?model.TypeIndex) Error!void {
        const inputs = try calc.layout_fields(call.native_inputs, false);
        const outputs = try calc.layout_fields(call.native_outputs, false);
        call.native_props = .{ .inputs_placement = inputs, .outputs_placement = outputs };
        const arc_header = header orelse return;
        const header_placement = calc.placements[@backingInt(arc_header)];

        var placement: model.MemoryPlacement = .{ .size = 0, .alignment = 1 };
        const arc_offset = try append_field(&placement, header_placement, false);
        const inputs_offset = try append_field(&placement, inputs, false);
        const outputs_offset = try append_field(&placement, outputs, false);
        const error_code_offset = try append_field(&placement, model.GenericCall.error_code_type.abi_placement(), false);
        placement.size = try aligned_size(placement);
        call.arc_layout = .{
            .placement = placement,
            .arc_header = arc_header,
            .arc_offset = arc_offset,
            .inputs_offset = inputs_offset,
            .outputs_offset = outputs_offset,
            .error_code_offset = error_code_offset,
        };
    }
};

fn append_field(placement: *model.MemoryPlacement, field: model.MemoryPlacement, is_union: bool) error{Overflow}!u64 {
    placement.alignment = @max(placement.alignment, field.alignment);
    if (is_union) {
        placement.size = @max(placement.size, field.size);
        return 0;
    }
    const offset = try aligned_size(.{ .size = placement.size, .alignment = field.alignment });
    placement.size = try std.math.add(u64, offset, field.size);
    return offset;
}

fn aligned_size(placement: model.MemoryPlacement) error{Overflow}!u64 {
    const remainder = placement.size % placement.alignment;
    if (remainder == 0) return placement.size;
    return std.math.add(u64, placement.size, placement.alignment - remainder);
}
