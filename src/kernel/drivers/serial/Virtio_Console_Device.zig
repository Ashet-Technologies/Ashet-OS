const std = @import("std");
const ashet = @import("../../main.zig");
const logger = std.log.scoped(.@"virtio-console");
const virtio = @import("virtio");

const Virtio_Console_Device = @This();
const Driver = ashet.drivers.Driver;

const queue_size = 8;
const eventq = 0;
const statusq = 1;

driver: Driver = .{
    .name = "Virtio Console Device",
    .class = .{
        .serial = .{
            .writeFn = write_some,
        },
    },
},

regs: *volatile virtio.ControlRegs,

vq: virtio.queue.VirtQ(queue_size),

pub fn init(allocator: std.mem.Allocator, index: usize, regs: *volatile virtio.ControlRegs) !*Virtio_Console_Device {
    _ = index;

    logger.info("initializing console device {*}", .{regs});

    const console_dev = &regs.device.console;
    _ = console_dev;

    _ = try regs.negotiateFeatures(.default);

    const device = try allocator.create(Virtio_Console_Device);
    errdefer allocator.destroy(device);

    device.* = Virtio_Console_Device{
        .regs = regs,
        .vq = undefined,
    };

    try device.vq.init(eventq, regs);

    regs.status |= virtio.DeviceStatus.driver_ok;

    return device;
}

fn write_some(driver: *Driver, msg: []const u8, mode: ashet.drivers.SerialPort.WriteMode) usize {
    const device: *Virtio_Console_Device = driver.resolve(Virtio_Console_Device, "driver");

    _ = device;
    _ = msg;
    _ = mode;

    return 0;
}

fn poll(driver: *Driver) void {
    const device: *Virtio_Console_Device = driver.resolve(Virtio_Console_Device, "driver");

    //
    _ = device;
}
