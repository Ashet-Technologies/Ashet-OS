const std = @import("std");
const virtio = @import("virtio.zig");

/// Device-specific configuration for a VirtIO console.
pub const Config = extern struct {
    /// Can be read when `FeatureFlag.size` was negotiated.
    cols: u16,

    /// Can be read when `FeatureFlag.size` was negotiated.
    rows: u16,

    /// Can be read when `FeatureFlag.multiport` was negotiated.
    max_nr_ports: u32,

    /// Can be written when `FeatureFlag.emerg_write` was negotiated.
    emerg_wr: u32,
};

/// Feature bits for the VirtIO console device.
pub const FeatureFlag = struct {
    /// Configuration cols and rows are valid.
    pub const size = virtio.FeatureFlag.new(0);

    /// Device has support for multiple ports; max_nr_ports is valid and control virtqueues will be used.
    pub const multiport = virtio.FeatureFlag.new(1);

    /// Device has support for emergency write. Configuration field emerg_wr is valid.
    pub const emerg_write = virtio.FeatureFlag.new(2);
};

/// A port on the VirtIO console device.
pub const Port_ID = enum(u32) {
    _,

    pub fn index(pid: Port_ID) usize {
        return @backingInt(pid);
    }
};

/// Header shared by the console's control queues.
pub const Control_Message = extern struct {
    /// Port number
    id: Port_ID,

    /// The kind of control event
    event: Event,

    /// Extra information for the event
    value: u16,

    pub fn format(msg: Control_Message, writer: *std.Io.Writer) !void {
        try writer.print("ControlMessage(id={}, event={}, value={})", .{
            @backingInt(msg.id),
            msg.event,
            msg.value,
        });
    }

    /// Control events sent between the driver and device.
    pub const Event = enum(u16) {
        /// Sent by the driver at initialization to indicate that it is ready to
        /// receive control messages.
        /// A value of 1 indicates success, and 0 indicates failure.
        /// The port number id is unused.
        device_ready = 0,

        /// Sent by the device, to create a new port. value is unused.
        device_add = 1,

        /// Sent by the device, to remove an existing port. value is unused.
        device_remove = 2,

        /// Sent by the driver in response to the device’s VIRTIO_CONSOLE_PORT_ADD message,
        /// to indicate that the port is ready to be used.
        ///
        /// A value of 1 indicates success, and 0 indicates failure.
        port_ready = 3,

        /// Sent by the device to nominate a port as a console port. There
        /// MAY be more than one console port.
        console_port = 4,

        /// Sent by the device to indicate a console size change. value is unused.
        /// The buffer is followed by the number of columns and rows:
        /// struct virtio_console_resize {
        ///     le16 cols;
        ///     le16 rows;
        /// };
        resize = 5,

        /// This message is sent by both the device and the driver.
        ///
        /// value indicates the state: 0 (port closed) or 1 (port open).
        ///
        /// This allows for ports to be used directly by guest and host processes to communicate in an application-defined manner.
        port_open = 6,

        /// Sent by the device to give a tag to the port. This control command is immediately
        /// followed by the UTF-8 name of the port for identification within the guest (without a NUL terminator).
        port_name = 7,

        _,
    };
};

comptime {
    std.debug.assert(@sizeOf(Control_Message) == 8);
    std.debug.assert(@offsetOf(Control_Message, "id") == 0);
    std.debug.assert(@offsetOf(Control_Message, "event") == 4);
    std.debug.assert(@offsetOf(Control_Message, "value") == 6);
}
