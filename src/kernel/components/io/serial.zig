const std = @import("std");
const ashet = @import("../../main.zig");

const abi = ashet.abi.io.serial;
const Driver = ashet.drivers.Driver;
const AsyncCall = ashet.overlapped.AsyncCall;

var next_device_id: u32 = 0;

/// Returns a new device id for the serial port enumeration.
pub fn allocate_device_id() abi.SerialPortID {
    const id: abi.SerialPortID = @fromBackingInt(next_device_id);
    next_device_id += 1;
    return id;
}

/// A registered serial device accepts independent queues for receiving and
/// transmitting. The hardware callbacks move bytes that are ready on this tick.
pub const Device = struct {
    id: abi.SerialPortID,
    /// Reads available bytes into a nonempty buffer and reports why reception stopped.
    read_ready: *const fn (*Driver, []u8) Read_Result,
    write_ready: *const fn (*Driver, []const u8) usize,

    opened: bool = false,
    reads: Transfers = .{},
    writes: Transfers = .{},

    /// The number of bytes read and the reception status for that batch.
    pub const Read_Result = struct { usize, abi.SerialPortError };

    fn tick(device: *Device) void {
        const driver = ashet.drivers.resolveDriver(.serial, device);

        device.poll_read(driver);
        device.poll_write(driver);
    }

    fn poll_read(device: *Device, driver: *Driver) void {
        const reads = &device.reads;
        const call = reads.queue.get_head() orelse return;
        const inputs = call.arc.cast(abi.Read).inputs;

        var stop_reason: abi.SerialPortError = .none;
        if (reads.offset < inputs.data_len) {
            const count, const reason = device.read_ready(driver, inputs.data_ptr[reads.offset..inputs.data_len]);
            reads.offset += count;
            stop_reason = reason;
        }
        if (stop_reason != .none or reads.offset == inputs.data_len) {
            reads.finish(abi.Read, .{ .read = reads.offset, .stop_reason = stop_reason });
        }
    }

    fn poll_write(device: *Device, driver: *Driver) void {
        const writes = &device.writes;
        const call = writes.queue.get_head() orelse return;
        const inputs = call.arc.cast(abi.Write).inputs;

        if (writes.offset < inputs.data_len) {
            writes.offset += device.write_ready(driver, inputs.data_ptr[writes.offset..inputs.data_len]);
        }
        if (writes.offset == inputs.data_len) {
            writes.finish(abi.Write, .{ .written = inputs.data_len });
        }
    }

    fn close(device: *Device) void {
        while (device.reads.queue.get_head() != null) {
            device.reads.finish(abi.Read, error.InvalidHandle);
        }
        while (device.writes.queue.get_head() != null) {
            device.writes.finish(abi.Write, error.InvalidHandle);
        }
        device.opened = false;
    }
};

const Transfers = struct {
    queue: ashet.overlapped.WorkQueue = .{ .wakeup_thread = null },
    offset: usize = 0,

    fn enqueue(transfers: *Transfers, call: *AsyncCall) void {
        call.cancel_context = transfers;
        call.cancel_fn = cancel;
        transfers.queue.enqueue(call, null);
    }

    fn finish(transfers: *Transfers, comptime Op: type, result: Op.Error!Op.Outputs) void {
        const call, _ = transfers.queue.dequeue().?;
        transfers.offset = 0;
        call.finalize(Op, result);
    }

    fn cancel(call: *AsyncCall) void {
        const transfers: *Transfers = @ptrCast(@alignCast(call.cancel_context.?));

        if (transfers.queue.get_head() == call) {
            transfers.offset = 0;
        }
        const removed = transfers.queue.remove(call);
        std.debug.assert(removed);
    }
};

pub const SerialPort = struct {
    pub const Destructor = ashet.resources.Destructor(@This(), destroy_port);

    system_resource: ashet.resources.SystemResource = .{ .type = .io_serial_serial_port },
    device: *Device,

    /// Closes the device and destroys the port resource.
    pub const destroy = Destructor.destroy;

    /// Exclusively opens the registered serial device with the given ID.
    pub fn open(id: abi.SerialPortID) error{ NotFound, ResourceBusy, SystemResources }!*SerialPort {
        var devices = ashet.drivers.enumerate(.serial);
        const device = while (devices.next()) |candidate| {
            if (candidate.id == id) {
                break candidate;
            }
        } else return error.NotFound;

        if (device.opened)
            return error.ResourceBusy;
        device.opened = true;

        errdefer device.close();

        const port = ashet.memory.type_pool(SerialPort).alloc() catch return error.SystemResources;
        port.* = .{ .device = device };
        return port;
    }

    fn destroy_port(port: *SerialPort) void {
        port.device.close();
        ashet.memory.type_pool(SerialPort).free(port);
    }
};

/// Queues a read on an open serial device.
pub fn begin_read(call: *AsyncCall, inputs: abi.Read.Inputs) void {
    const port = ashet.resources.resolve(SerialPort, call.resource_owner, inputs.port.as_resource()) catch {
        return call.finalize(abi.Read, error.InvalidHandle);
    };
    port.device.reads.enqueue(call);
}

/// Queues a write on an open serial device.
pub fn begin_write(call: *AsyncCall, inputs: abi.Write.Inputs) void {
    const port = ashet.resources.resolve(SerialPort, call.resource_owner, inputs.port.as_resource()) catch {
        return call.finalize(abi.Write, error.InvalidHandle);
    };
    port.device.writes.enqueue(call);
}

/// Advances queued reads and writes for each registered serial device.
pub fn tick() void {
    var devices = ashet.drivers.enumerate(.serial);
    while (devices.next()) |device| {
        device.tick();
    }
}
