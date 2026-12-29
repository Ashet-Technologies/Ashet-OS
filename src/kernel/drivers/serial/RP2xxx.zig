//! RaspberryPi RP2020 and RP2350 UART
const std = @import("std");
const ashet = @import("../../main.zig");
const Driver = ashet.drivers.Driver;
const hal = @import("rp2350-hal");

const RP2xxx = @This();

const WriteMode = ashet.drivers.SerialPort.WriteMode;

driver: Driver,
device: hal.uart.UART,

pub fn init(comptime clock_config: hal.clocks.config.Global, id: hal.uart.UART, baud_rate: u32) !RP2xxx {
    try id.apply_runtime(.{
        .baud_rate = baud_rate,
        .clock_config = clock_config,
    });

    return .{
        .driver = .{
            .name = switch (id) {
                hal.uart.instance.UART0 => "RP2xxx UART0",
                hal.uart.instance.UART1 => "RP2xxx UART1",
                _ => unreachable,
            },
            .class = .{
                .serial = .{
                    .id = ashet.io.serial.allocate_device_id(),
                    .write_ready = write_ready,
                    .read_ready = read_ready,
                },
            },
        },
        .device = id,
    };
}

fn instance(dri: *Driver) *RP2xxx {
    return @fieldParentPtr("driver", dri);
}

fn read_ready(dri: *Driver, buffer: []u8) ashet.io.serial.Device.Read_Result {
    const dev = instance(dri);

    for (buffer, 0..) |*char, i| {
        const maybe_chr = dev.device.read_word() catch |err| return switch (err) {
            error.OverrunError => .{ i, .overrun_error },
            error.BreakError => .{ i, .break_detected },
            error.ParityError => .{ i, .parity_error },
            error.FramingError => .{ i, .framing_error },
            error.Timeout => unreachable,
        };

        char.* = maybe_chr orelse return .{ i, .none };
    }
    return .{ buffer.len, .none };
}

fn write_ready(dri: *Driver, msg: []const u8) usize {
    const dev = instance(dri);

    for (msg, 0..) |char, i| {
        if (!dev.device.is_writeable())
            return i;
        _ = dev.device.write_blocking(&.{char}, .no_deadline) catch @panic("failed to write uart");
    }

    return msg.len;
}
