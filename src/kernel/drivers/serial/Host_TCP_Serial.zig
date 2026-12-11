//! Carries hosted serial bytes over a dedicated TCP stream.

const std = @import("std");
const ashet = @import("../../main.zig");
const Tcp_Stream = @import("../../port/hosted/tcp.zig").Stream;
const Driver = ashet.drivers.Driver;
const Serial_Device = ashet.drivers.Serial_Device;
const Port = @This();
const logger = std.log.scoped(.hosted);

driver: Driver,
stream: Tcp_Stream,

/// Connects a hosted serial port and prepares it for nonblocking transfers.
pub fn init(io: std.Io, endpoint: std.Io.net.IpAddress, id: ashet.abi.io.serial.SerialPortID) !Port {
    return .{
        .stream = try Tcp_Stream.connect(io, endpoint, .nonblocking),
        .driver = .{
            .name = "Hosted TCP Serial",
            .class = .{ .serial_device = .{
                .id = id,
                .read_ready = read_ready,
                .write_ready = write_ready,
            } },
        },
    };
}

fn read_ready(driver: *Driver, bytes: []u8) Serial_Device.Read_Result {
    const port = driver.resolve(Port, "driver");
    const count = port.stream.try_read(bytes) catch {
        port.stream.close();
        return .{ 0, .none };
    };
    return .{ count, .none };
}

fn write_ready(driver: *Driver, bytes: []const u8) usize {
    const port = driver.resolve(Port, "driver");
    if (port.stream.is_open()) {
        if (port.stream.try_write(bytes)) |written| {
            return written;
        } else |_| {
            port.stream.close();
        }
    }

    logger.warn("TCP serial port {d} is disconnected, dropping {d} bytes", .{
        @backingInt(driver.class.serial_device.id), bytes.len,
    });
    return bytes.len;
}
