const std = @import("std");
const ashet = @import("../../main.zig");
const logger = std.log.scoped(.@"virtio-console");
const virtio = @import("virtio");

const Virtio_Console_Device = @This();
const Driver = ashet.drivers.Driver;

fn data_receiveq(port: usize) u16 {
    return if (port == 0)
        0
    else
        @intCast(2 + 2 * port); // 4 + 2 * (port - 1)
}

fn data_transmitq(port: usize) u16 {
    return if (port == 0)
        1
    else
        @intCast(3 + 2 * port); // 4 + 2 * (port - 1) + 1
}

const control_receiveq = 2;
const control_transmitq = 3;

/// queue up to 4 transmits at once
const queue_size = 4;

/// 64 byte per receive buffer
const receive_buffer_size = 64;

const Port = struct {
    driver: Driver = .{
        .name = "Virtio Console Device",
        .class = .{
            .serial = .{
                .writeFn = write_some,
            },
        },
    },
    transmitq: virtio.queue.VirtQ(queue_size),
    receiveq: virtio.queue.VirtQ(queue_size),

    receive_buffers: [queue_size][receive_buffer_size]u8 = undefined,
};

regs: *volatile virtio.ControlRegs,

ctrl_tx: virtio.queue.VirtQ(queue_size),
ctrl_rx: virtio.queue.VirtQ(queue_size),

ports: []Port,

pub fn init(allocator: std.mem.Allocator, device_index: usize, regs: *volatile virtio.ControlRegs) !*Virtio_Console_Device {
    _ = device_index;

    logger.info("initializing console device {*}", .{regs});

    const console_dev = &regs.device.console;

    for ("Hello, World!\r\n") |c| {
        console_dev.emerg_wr = c;
    }

    const requested_feature_set = virtio.FeatureSet.default.add(virtio.console.FeatureFlag.multiport);

    const negotiated_feature_set = try regs.negotiateFeatures(requested_feature_set);

    logger.info("requested: {f}, negotiated: {f}", .{
        requested_feature_set,
        negotiated_feature_set,
    });

    const port_count = if (negotiated_feature_set.contains(virtio.console.FeatureFlag.multiport))
        console_dev.max_nr_ports
    else
        1;

    if (port_count < 1)
        return error.InvalidDeviceConfig;

    const device = try allocator.create(Virtio_Console_Device);
    errdefer allocator.destroy(device);

    device.* = Virtio_Console_Device{
        .regs = regs,

        .ports = undefined,

        .ctrl_tx = undefined,
        .ctrl_rx = undefined,
    };

    logger.info("detected serial port device with {} ports", .{port_count});

    try device.ctrl_rx.init(control_receiveq, regs);
    try device.ctrl_tx.init(control_transmitq, regs);

    device.ports = try allocator.alloc(Port, port_count);
    errdefer allocator.free(device.ports);

    for (device.ports, 0..) |*port, index| {
        port.* = .{
            .receiveq = undefined,
            .transmitq = undefined,
        };

        try port.receiveq.init(data_transmitq(index), regs);
        try port.transmitq.init(data_receiveq(index), regs);

        for (&port.receive_buffers) |*rx_buffer| {
            port.receiveq.pushDescriptorRaw(rx_buffer, rx_buffer.len, .write, true, true);
        }

        // Make the buffers available to the device:
        port.receiveq.exec();
    }

    regs.status |= virtio.DeviceStatus.driver_ok;

    return device;
}

fn write_some(driver: *Driver, msg: []const u8, mode: ashet.drivers.SerialPort.WriteMode) usize {
    const device: *Port = driver.resolve(Port, "driver");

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
