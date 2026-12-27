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

regs: *volatile virtio.ControlRegs,
ports: []Port,

ctrlmsg_tx: [queue_size]Control_Message = undefined,
ctrlmsg_rx: [queue_size]Control_Message = undefined,

ctrl_tx: virtio.queue.VirtQ(queue_size),
ctrl_rx: virtio.queue.VirtQ(queue_size),

ticker: ashet.drivers.Tick = .init(tick_driver),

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

        // port.transmitq.submit_descriptor_slice(.device_read, u8, "Hello, Port!\r\n");

    }

    if (is_multiport) {
        // prime the control messages
        for (&device.ctrlmsg_rx) |*buf| {
            device.ctrl_rx.submit_descriptor(.device_write, Control_Message, buf);
        }

        device.send_control_msg(.{
            .event = .device_ready,
            .id = @fromBackingInt(0),
            .value = 1,
        });

        ashet.drivers.register_tick(&device.ticker);
    }

    for (device.ports) |*port| {
        ashet.drivers.install(&port.driver);
    }

    return device;
}

fn send_control_msg(device: *Virtio_Console_Device, msg: Control_Message) void {
    device.ctrl_tx.submit_descriptor(.device_read, virtio.console.Control_Message, &msg);
    _ = device.ctrl_tx.wait_used(.auto_release);
}

fn tick_driver(tick: *ashet.drivers.Tick) void {
    const device: *Virtio_Console_Device = @alignCast(@fieldParentPtr("ticker", tick));

    var first = false;

    while (device.ctrl_rx.try_fetch_used(.auto_release)) |mode| {
        if (!first) {
            logger.warn("events:", .{});
            first = true;
        }

        const msg = &device.ctrlmsg_rx[mode.id.index()];
        logger.warn("received event: {} / {f}", .{ mode, msg });

        switch (msg.event) {
            .device_add => {
                const port = &device.ports[msg.id.index()];
                if (port.is_present) {
                    logger.err("device sent device_add twice for port {}", .{msg.id.index()});
                }
                port.is_present = true;

                // Sent by the driver in response to the device’s VIRTIO_CONSOLE_PORT_ADD message,
                // to indicate that the port is ready to be used.
                // A value of 1 indicates success, and 0 indicates failure.
                device.send_control_msg(.{
                    .id = msg.id,
                    .event = .port_ready,
                    .value = 1,
                });

                // This message is sent by both the device and the driver.
                // value indicates the state: 0 (port closed) or 1 (port open).
                // This allows for ports to be used directly by guest and host processes
                // to communicate in an application-defined manner.
                device.send_control_msg(.{
                    .id = msg.id,
                    .event = .port_open,
                    .value = 1,
                });
            },

            // Sent by the device to nominate a port as a console port.
            // There MAY be more than one console port.
            .console_port => {
                const port = &device.ports[msg.id.index()];
                port.is_console = true;
            },

            else => {
                logger.warn("unsupported control event: {} => {f}", .{ msg.event, msg });
            },
        }

        // Feed the message back:
        msg.* = undefined;
        device.ctrl_rx.submit_descriptor(.device_write, Control_Message, msg);
    }
}

const Port = struct {
    const ReceiveBuffer = [receive_buffer_size]u8;

    id: usize,
    driver: Driver,
    transmitq: virtio.queue.VirtQ(queue_size),
    receiveq: virtio.queue.VirtQ(queue_size),

    receive_buffers: [queue_size]ReceiveBuffer = undefined,

    /// read position inside ready_buffer. when beyond buffer end, ready_buffer is exhausted.
    ready_buffer_pos: usize = receive_buffer_size,

    /// a buffer containing already received data.
    ready_buffer: ReceiveBuffer = undefined,

    /// If `true`, the host device told us that the port is actually available.
    is_present: bool = false,

    /// If `true`, the host device told us that the port is a console port.
    is_console: bool = false,
};

fn read_ready_data(driver: *Driver, buffer: []u8) ashet.io.serial.Device.Read_Result {
    const port: *Port = driver.resolve(Port, "driver");

    if (buffer.len == 0)
        return .{ 0, .none };

    var write_offset: usize = 0;

    while (true) {
        const available = port.ready_buffer.len - port.ready_buffer_pos;
        if (available > 0) {
            const taken = @min(buffer.len - write_offset, available);
            @memcpy(
                buffer[write_offset..][0..taken],
                port.ready_buffer[port.ready_buffer_pos..][0..taken],
            );
            port.ready_buffer_pos += taken;
            write_offset += taken;

            if (write_offset >= buffer.len) {
                std.debug.assert(write_offset == buffer.len);
                return .{ write_offset, .none };
            }
        }
        std.debug.assert(port.ready_buffer_pos >= port.ready_buffer.len);

        const used = port.receiveq.try_fetch_used(.auto_release) orelse return .{ write_offset, .none };

        // We trust our host driver:
        std.debug.assert(used.len <= port.receive_buffers[0].len);

        const index = used.id.index();

        const rx_buffer = &port.receive_buffers[index];

        port.ready_buffer_pos = port.ready_buffer.len - used.len;
        @memcpy(
            port.ready_buffer[port.ready_buffer_pos..],
            rx_buffer[0..used.len],
        );

        // logger.debug("received data from serial {}: id={}, len={}", .{
        //     port.id,
        //     used.id,
        //     used.len,
        // });
        // logger.debug("  data:       '{x}'", .{rx_buffer[0..used.len]});

        port.receiveq.submit_descriptor_slice(.device_write, u8, rx_buffer);
    }

    return .{ 0, .none };
}

fn write_ready_data(driver: *Driver, data: []const u8) usize {
    const port: *Port = driver.resolve(Port, "driver");

    // TODO: Implement this with a potentially asynchronous approach
    //       if it shows necessary.
    port.transmitq.submit_descriptor_slice(.device_read, u8, data);
    const used = port.transmitq.wait_used(.auto_release);

    return used.len;

    // logger.info("discarding data for serial {}: {x}", .{ device.id, data });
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
