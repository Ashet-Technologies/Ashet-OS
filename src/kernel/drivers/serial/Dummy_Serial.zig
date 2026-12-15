//! Provides a serial port that discards writes and never receives bytes.

const ashet = @import("../../main.zig");
const Driver = ashet.drivers.Driver;
const Serial_Device = ashet.drivers.Serial_Device;

/// Creates the dummy serial driver for the given port ID.
pub fn init(id: ashet.abi.io.serial.SerialPortID) Driver {
    return .{
        .name = "Dummy Serial",
        .class = .{ .serial_device = .{
            .id = id,
            .read_ready = read_ready,
            .write_ready = write_ready,
        } },
    };
}

fn read_ready(_: *Driver, _: []u8) Serial_Device.Read_Result {
    return .{ 0, .none };
}

fn write_ready(_: *Driver, bytes: []const u8) usize {
    return bytes.len;
}
