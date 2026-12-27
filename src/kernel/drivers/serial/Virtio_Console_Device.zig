const std = @import("std");
const ashet = @import("../../main.zig");
const logger = std.log.scoped(.@"virtio-console");
const virtio = @import("virtio");

const Virtio_Console_Device = @This();
const Driver = ashet.drivers.Driver;

const Control_Message = virtio.console.Control_Message;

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
    id: usize,
    driver: Driver,
    transmitq: virtio.queue.VirtQ(queue_size),
    receiveq: virtio.queue.VirtQ(queue_size),

    receive_buffers: [queue_size][receive_buffer_size]u8 = undefined,
};

regs: *volatile virtio.ControlRegs,
ports: []Port,

ctrlmsg_tx: [queue_size]Control_Message = undefined,
ctrlmsg_rx: [queue_size]Control_Message = undefined,

ctrl_tx: virtio.queue.VirtQ(queue_size),
ctrl_rx: virtio.queue.VirtQ(queue_size),

pub fn init(allocator: std.mem.Allocator, device_index: usize, regs: *volatile virtio.ControlRegs) !*Virtio_Console_Device {
    _ = device_index;

    logger.info("initializing console device {*}", .{regs});

    const console_dev = &regs.device.console;

    const requested_feature_set = virtio.FeatureSet
        .default
        .add(virtio.console.FeatureFlag.multiport)
        .add(virtio.console.FeatureFlag.emerg_write);

    const negotiated_feature_set = try regs.negotiateFeatures(requested_feature_set);

    if (negotiated_feature_set.contains(virtio.console.FeatureFlag.emerg_write)) {
        for ("Hello, Emergency!\r\n") |c| {
            console_dev.emerg_wr = c;
        }
    }

    logger.info("requested: {f}, negotiated: {f}", .{
        requested_feature_set,
        negotiated_feature_set,
    });

    const is_multiport = negotiated_feature_set.contains(virtio.console.FeatureFlag.multiport);

    const port_count = if (is_multiport)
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

    if (is_multiport) {
        for (&device.ctrlmsg_rx) |*buf| {
            device.ctrl_rx.submit_descriptor(.device_write, Control_Message, buf);
        }
    }

    device.ports = try allocator.alloc(Port, port_count);
    errdefer allocator.free(device.ports);

    for (device.ports, 0..) |*port, index| {
        port.* = .{
            .id = index,
            .driver = .{
                .name = "Virtio Serial Port",
                .class = .{
                    .serial = .{
                        .id = ashet.io.serial.allocate_device_id(),
                        .read_ready = read_ready_data,
                        .write_ready = write_ready_data,
                    },
                },
            },

            .receiveq = undefined,
            .transmitq = undefined,
        };

        try port.receiveq.init(data_receiveq(index), regs);
        try port.transmitq.init(data_transmitq(index), regs);
    }

    regs.status |= virtio.DeviceStatus.driver_ok;

    for (device.ports, 0..) |*port, index| {
        _ = index;

        // Make the receive buffers available to the device:
        for (&port.receive_buffers) |*rx_buffer| {
            port.receiveq.submit_descriptor_slice(.device_write, u8, rx_buffer);
        }

        port.transmitq.submit_descriptor_slice(.device_read, u8, "Hello, Port!\r\n");

        // TODO: After creating and initializing each port, a
        // VIRTIO_CONSOLE_PORT_READY control message is sent to the device for that port so the device
        // can let the driver know of any additional configuration options set for that port.
    }

    for (device.ports) |*port| {
        ashet.drivers.install(&port.driver);
    }

    return device;
}

fn read_ready_data(driver: *Driver, buffer: []u8) ashet.io.serial.Device.Read_Result {
    const device: *Port = driver.resolve(Port, "driver");

    _ = buffer;

    if (device.receiveq.try_fetch_used(.auto_release)) |used| {
        const index = used.id.index();
        if (used.len > 0) {
            logger.info("received data from serial {}: id={}, len={}", .{
                device.id,
                used.id,
                used.len,
            });
            logger.info("  data:       '{x}'", .{device.receive_buffers[index][0..used.len]});
            logger.info("  descriptor: {}", .{device.receiveq.descriptors[index]});
        }
        device.receiveq.submit_descriptor_slice(.device_write, u8, &device.receive_buffers[index]);
    }

    return .{ 0, .none };
}

fn write_ready_data(driver: *Driver, data: []const u8) usize {
    const device: *Port = driver.resolve(Port, "driver");

    logger.info("discarding data for serial {}: {x}", .{ device.id, data });

    return 0;
}

comptime {
    std.debug.assert(data_receiveq(0) == 0);
    std.debug.assert(data_transmitq(0) == 1);
    std.debug.assert(control_receiveq == 2);
    std.debug.assert(control_transmitq == 3);
    std.debug.assert(data_receiveq(1) == 4);
    std.debug.assert(data_transmitq(1) == 5);
    std.debug.assert(data_receiveq(2) == 6);
    std.debug.assert(data_transmitq(2) == 7);
}
