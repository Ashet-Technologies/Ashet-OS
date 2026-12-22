//!
//! Hosted Linux PC
//!

const std = @import("std");
const ashet = @import("../../../../main.zig");
const args_parser = @import("args");
const logger = std.log.scoped(.@"hosted-windows");
const hosted = @import("../../../hosted/initialize.zig");

pub const machine_config = ashet.ports.MachineConfig{
    .load_sections = .{ .data = false, .bss = false },
    .memory_protection = null,
    .initialize = initialize,
    .early_initialize = early_initialize,
    .debug_write = hosted.debug_write,
    .get_linear_memory_region = hosted.get_linear_memory_region,
    .get_tick_count_ms = hosted.get_tick_count_ms,
    .halt = null,
};

fn early_initialize() void {
    const no_color_flag = ashet.platform.hosted.process_init.environ_map.get("NOCOLOR");
    if (no_color_flag != null) {
        ashet.Debug.ansi = false;
    }
}

fn initialize() !void {
    // The ASHEX loader copies application code into linear memory.

    // Make the linear memory executable, otherwise Windows execution
    // will fail for applications:
    const linear_memory = hosted.get_linear_memory_region();
    var base: ?std.os.windows.PVOID = @ptrFromInt(linear_memory.base);
    var length = linear_memory.length;
    var old_protection: std.os.windows.PAGE = undefined;
    const status = std.os.windows.ntdll.NtProtectVirtualMemory(
        std.os.windows.GetCurrentProcess(),
        &base,
        &length,
        .{ .EXECUTE_READWRITE = true },
        &old_protection,
    );
    if (status != .SUCCESS) return std.os.windows.unexpectedStatus(status);

    try hosted.initialize(video_drivers);
}

const video_drivers: std.StaticStringMap(hosted.VideoDriverCtor) = .initComptime(.{});

comptime {
    // Provide some global symbols.
    // We can fake the {flash,data,bss}_{start,end} symbols,
    // as we know that these won't overlap with linmem anyways:
    asm (
    // Freakin' Windows linking.
    // On Windows, symbols are prefixed with an additional "_"!
        \\
        \\.global ___kernel_stack_start
        \\.global ___kernel_stack_end
        \\___kernel_stack_start:
        \\.space 8 * 1024 * 1024        # 8 MB of stack
        \\___kernel_stack_end:
        \\
        \\.align 4096
        \\.global ___kernel_flash_start
        \\.global ___kernel_flash_end
        \\.global ___kernel_data_start
        \\.global ___kernel_data_end
        \\.global ___kernel_bss_start
        \\.global ___kernel_bss_end
        \\___kernel_flash_start:
        \\___kernel_flash_end:
        \\___kernel_data_start:
        \\___kernel_data_end:
        \\___kernel_bss_start:
        \\___kernel_bss_end:
    );
}
