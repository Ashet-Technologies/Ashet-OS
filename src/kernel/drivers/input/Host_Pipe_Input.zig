//! Receives Ashet input records from a host pipe.

const std = @import("std");
const ashet = @import("../../main.zig");

const Io = std.Io;
const Driver = ashet.drivers.Driver;
const Host_Pipe_Input = @This();
const logger = std.log.scoped(.hosted);

// Kind, down flag, two little-endian 16-bit values, two reserved bytes.
const Record = [8]u8;
const RecordKind = enum(u8) {
    key = 1,
    motion = 2,
    button = 3,
    scroll = 4,
};

io: Io,
pipe: Io.File,
storage: [32]Record = undefined,
records: Io.Queue(Record) = undefined,
read_task: Io.Future(anyerror!void) = undefined,

driver: Driver = .{
    .name = "Hosted Pipe Input",
    .class = .{ .input = .{ .pollFn = poll } },
},

pub fn init(device: *Host_Pipe_Input, io: Io, pipe: Io.File) !void {
    const stat = try pipe.stat(io);
    if (stat.kind != .named_pipe) {
        return error.ExpectedInputPipe;
    }

    device.* = .{ .io = io, .pipe = pipe };
    device.records = .init(&device.storage);
    device.read_task = try io.concurrent(read_pipe, .{device});
}

fn read_pipe(device: *Host_Pipe_Input) anyerror!void {
    defer device.records.close(device.io);

    // Blocking host I/O stays on an I/O worker. Only the kernel tick injects
    // input into Ashet's event queue.
    var record: Record = undefined;
    var used: usize = 0;
    while (true) {
        const len = device.pipe.readStreaming(device.io, &.{record[used..]}) catch |err| switch (err) {
            error.EndOfStream => {
                if (used != 0) {
                    return error.TruncatedInputRecord;
                }
                return;
            },
            error.WouldBlock => {
                try Io.sleep(device.io, .fromMilliseconds(1), .awake);
                continue;
            },
            else => return err,
        };
        used += len;
        if (used == record.len) {
            try device.records.putOne(device.io, record);
            used = 0;
        }
    }
}

fn poll(driver: *Driver) void {
    const device: *Host_Pipe_Input = @alignCast(@fieldParentPtr("driver", driver));

    // A scroll record can generate two raw events. Leave time for the rest
    // of the tick even if the host queues a burst of input.
    var batch: [8]Record = undefined;
    const count = device.records.getUncancelable(device.io, &batch, 0) catch {
        device.read_task.await(device.io) catch |err| input_failure("read input pipe", err);
        std.process.exit(0);
    };
    for (batch[0..count]) |*record| {
        dispatch(record) catch |err| input_failure("dispatch input pipe record", err);
    }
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

fn input_failure(comptime action: []const u8, err: anyerror) noreturn {
    logger.err("could not " ++ action ++ ": {t}", .{err});
    std.process.exit(1);
}
