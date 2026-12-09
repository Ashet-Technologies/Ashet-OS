const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi");

comptime {
    const CC = std.lang.CallingConvention;
    std.debug.assert(CC.x86_ashetos.eql(.{ .x86_stdcall = .{ .incoming_stack_alignment = 4 } }));
    std.debug.assert(CC.arm_ashetos.eql(.{ .arm_aapcs = .{ .incoming_stack_alignment = 8 } }));
    std.debug.assert(CC.riscv32_ashetos.eql(.{ .riscv32_ilp32 = .{ .incoming_stack_alignment = 16 } }));

    const expected: CC = switch (builtin.cpu.arch) {
        .x86 => .x86_ashetos,
        .arm, .thumb => .arm_ashetos,
        .riscv32 => .riscv32_ashetos,
        else => @compileError("unsupported binding test architecture"),
    };
    std.debug.assert(CC.c.eql(expected));
    std.debug.assert(abi.cc.eql(expected));

    for (.{ abi.process.thread.ThreadFunction, abi.WidgetEventHandler, abi.DesktopEventHandler }) |Callback| {
        const callback_cc = @typeInfo(@typeInfo(Callback).pointer.child).@"fn".attrs.@"callconv";
        std.debug.assert(callback_cc.eql(expected));
    }
}

pub fn main() !void {
    const shared_memory = try abi.shm.create(16);
    defer abi.resources.release(shared_memory.as_resource());
    std.debug.assert(try abi.resources.get_type(shared_memory.as_resource()) == .shared_memory);

    const other = try abi.shm.create(16);
    abi.resources.destroy(other.as_resource());
}
