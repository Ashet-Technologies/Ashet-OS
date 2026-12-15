//! Receives Ashet input records over TCP.

const std = @import("std");
const ashet = @import("../../main.zig");
const TcpStream = @import("../../port/hosted/tcp.zig").Stream;

const Io = std.Io;
const Driver = ashet.drivers.Driver;
const Input = @This();
const logger = std.log.scoped(.hosted);

// Kind, down flag, two little-endian 16-bit values, two reserved bytes.
const Record = [8]u8;
const RecordKind = enum(u8) { key = 1, motion = 2, button = 3, scroll = 4 };

stream: TcpStream,
batch: [8 * @sizeOf(Record)]u8 = undefined,
used: usize = 0,

driver: Driver = .{
    .name = "Hosted TCP Input",
    .class = .{ .input = .{ .pollFn = poll } },
},

/// Connects to the host input stream for polling on the kernel tick.
pub fn init(device: *Input, io: Io, endpoint: Io.net.IpAddress) !void {
    device.* = .{ .stream = try TcpStream.connect(io, endpoint, .nonblocking) };
}

fn poll(driver: *Driver) void {
    const device: *Input = @alignCast(@fieldParentPtr("driver", driver));
    if (!device.stream.is_open())
        return;

    const received = device.stream.try_read(device.batch[device.used..]) catch |err| {
        device.stream.close();
        if (err == error.StreamClosed and device.used == 0)
            return;
        const reason = if (err == error.StreamClosed) error.TruncatedInputRecord else err;
        logger.warn("TCP input stopped: {t}", .{reason});
        return;
    };
    if (received == 0)
        return;

    const total = device.used + received;
    const complete = total - total % @sizeOf(Record);
    for (std.mem.bytesAsSlice(Record, device.batch[0..complete])) |*record| {
        dispatch(record) catch |err| {
            logger.warn("discarded TCP input record: {t}", .{err});
        };
    }
    device.used = total - complete;
    std.mem.copyForwards(u8, device.batch[0..device.used], device.batch[complete..total]);
}

fn dispatch(record: *const Record) !void {
    if (record[6] != 0 or record[7] != 0) {
        return error.InvalidInputRecord;
    }

    const kind = std.enums.fromInt(RecordKind, record[0]) orelse return error.InvalidInputRecord;
    const x = std.mem.readInt(i16, record[2..4], .little);
    const y = std.mem.readInt(i16, record[4..6], .little);

    switch (kind) {
        .key, .button => {
            if (record[1] > 1 or y != 0) {
                return error.InvalidInputRecord;
            }
            const code: u16 = @bitCast(x);
            const down = record[1] == 1;
            if (kind == .key) {
                const usage = std.enums.fromInt(ashet.abi.KeyUsageCode, code) orelse return error.InvalidInputRecord;
                ashet.input.push_raw_event(.{ .keyboard = .{ .usage = usage, .down = down } });
            } else {
                const button = try decode_button(code);
                ashet.input.push_raw_event(.{ .mouse_button = .{ .button = button, .down = down } });
            }
        },
        .motion, .scroll => {
            if (record[1] != 0) {
                return error.InvalidInputRecord;
            }
            if (kind == .motion) {
                ashet.input.push_raw_event(.{ .mouse_rel_motion = .{ .dx = x, .dy = y } });
            } else {
                try scroll(x, y);
            }
        },
    }
}

fn decode_button(code: u16) !ashet.abi.MouseButton {
    const button = std.enums.fromInt(ashet.abi.MouseButton, code) orelse return error.InvalidInputRecord;
    return switch (button) {
        .left, .right, .middle, .nav_previous, .nav_next => button,
        else => error.InvalidInputRecord,
    };
}

fn scroll(x: i16, y: i16) !void {
    if (x < -1 or x > 1 or y < -1 or y > 1) {
        return error.InvalidInputRecord;
    }
    if (x != 0) {
        logger.err("unsupported horizontal scroll step {d}", .{x});
    }
    if (y == 0) {
        return;
    }

    const button: ashet.abi.MouseButton = if (y < 0) .wheel_up else .wheel_down;
    ashet.input.push_raw_event(.{ .mouse_button = .{ .button = button, .down = true } });
    ashet.input.push_raw_event(.{ .mouse_button = .{ .button = button, .down = false } });
}
