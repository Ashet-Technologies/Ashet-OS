const std = @import("std");
const ashet = @import("../../main.zig");
const logger = std.log.scoped(.ashet_fb);
const machine = ashet.machine.peripherals;

const AVAPv1_Framebuffer = @This();
const Driver = ashet.drivers.Driver;
const Color = ashet.abi.Color;
const Resolution = ashet.abi.Size;

pub const width = 640;
pub const height = 400;

driver: Driver = .{
    .name = "AVAPv1 Framebuffer",
    .class = .{
        .video = .{
            .get_properties_fn = get_properties,
            .begin_write_pixels_fn = driver_begin_write_pixels,
            .mapping_fns = null,
            .vblank_fns = null, // TODO(gpu_support): We actually can do AVAPv1 vertical blanking intervals, but we can't do them trivially yet
        },
    },
},

device: std.Io.File,

pub fn init(
    file_name: []const u8,
) error{ FileNotFound, BadFile, DeviceUnresponsive, IoError }!AVAPv1_Framebuffer {
    var fb: AVAPv1_Framebuffer = .{
        .device = undefined,
    };

    logger.debug("try opening AVAPv1 device at \"{f}\"", .{
        std.zig.fmtString(file_name),
    });
    const io = ashet.platform.hosted.io();
    fb.device = std.Io.Dir.cwd().openFile(io, file_name, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.BadPathName, error.IsDir, error.NoDevice => return error.BadFile,
        else => return error.IoError,
    };
    errdefer fb.device.close(io);

    const ack = ping(fb.device) catch |err| switch (err) {
        error.Timeout => return error.DeviceUnresponsive,
        else => return error.IoError,
    };
    if (!ack) {
        logger.err("device did not respond to ping", .{});
        return error.DeviceUnresponsive;
    }

    // TODO(gpu_support): This needs to wander into the kernel:
    // ashet.video.load_splash_screen(.{
    //     .base = &fb.framebuffer,
    //     .width = 640,
    //     .height = 400,
    //     .stride = 640,
    // });

    return fb;
}

fn get_properties(driver: *Driver) ashet.video.DeviceProperties {
    _ = driver;
    // const vd = driver.resolve(AVAPv1_Framebuffer, "driver");
    return .{
        .resolution = .{
            .width = width,
            .height = height,
        },
        .buffer_support = .none,
        .flags = .{
            .allows_partial_update = true,
            .allows_unsynchronized_present = false,
            .allows_synchronized_present = true,
            .allows_nonpresenting_upload = true,
        },
    };
}

fn driver_begin_write_pixels(
    driver: *Driver,
    call: *ashet.overlapped.AsyncCall,
    rectangle: ashet.abi.Rectangle,
    pixels: []const Color,
    stride: usize,
    mode: ashet.abi.video.PresentMode,
) void {
    const vd = driver.resolve(AVAPv1_Framebuffer, "driver");

    vd.begin_write_pixels(rectangle, pixels, stride, mode) catch |err| {
        logger.err("video driver failure: {t}", .{err});
        const call_err: ashet.abi.video.WritePixels.Error = switch (err) {
            error.Overflow => @panic("Kernel did not sanitize inputs properly"),
            else => error.IoError,
        };
        return call.finalize(ashet.abi.video.WritePixels, call_err);
    };
    return call.finalize(ashet.abi.video.WritePixels, .{});
}

fn begin_write_pixels(
    vd: *AVAPv1_Framebuffer,
    rectangle: ashet.abi.Rectangle,
    pixels: []const Color,
    stride: usize,
    mode: ashet.abi.video.PresentMode,
) !void {
    logger.debug("write buffer({f}, {})", .{ rectangle, pixels.len });
    try write_rectangle(vd.device, rectangle, pixels, stride);

    // logger.debug("swap buffers", .{});
    switch (mode) {
        .dont_care => {},
        .immediate, .vblank => try swap_buffers(vd.device),
    }
}

fn ping(port: std.Io.File) !bool {
    try write_command(port, .ping, "");

    const deadline: Deadline = .from_ms(100);

    const header = try read_header(port, deadline);
    try read_discarding(port, header.length, deadline, .log);
    try read_footer(port, header, deadline);

    return header.ack;
}

pub fn write_buffer(port: std.Io.File, offset: u32, buffer: []const u8) !void {
    const length: u32 = std.math.cast(u32, buffer.len +| 4) orelse return error.Overflow;

    try write_header(port, length, .write_buffer);

    try write_all(port, std.mem.asBytes(&std.mem.nativeToLittle(u32, offset)));
    try write_all(port, buffer);

    try write_footer(port, length);

    const deadline: Deadline = .from_ms(100);

    const header = try read_header(port, deadline);
    try read_discarding(port, header.length, deadline, .log);
    try read_footer(port, header, deadline);

    if (header.ack == false) {
        logger.err("write_buffer did not ACK!", .{});
        return error.MissingAcknowledge;
    }
}

pub fn write_rectangle(port: std.Io.File, rectangle: ashet.abi.Rectangle, pixels: []const Color, stride: usize) !void {
    const pixel_count = @as(u32, rectangle.width) * rectangle.height;

    // [ x: u16, y: u16, width: u32, pixel: u8, … ]

    const length: u32 = std.math.cast(u32, pixel_count +| 8) orelse return error.Overflow;
    const x = std.math.cast(u16, rectangle.x).?;
    const y = std.math.cast(u16, rectangle.y).?;

    try write_header(port, length, .write_rectangle);

    try write_all(port, &int_slice(u16, x));
    try write_all(port, &int_slice(u16, y));
    try write_all(port, &int_slice(u32, rectangle.width));

    {
        comptime std.debug.assert(@sizeOf(Color) == @sizeOf(u8));
        var row: [*]const u8 = @ptrCast(pixels.ptr);
        for (0..rectangle.height) |_| {
            try write_all(port, row[0..rectangle.width]);
            row += stride;
        }
    }

    try write_footer(port, length);

    const deadline: Deadline = .from_ms(100);

    const header = try read_header(port, deadline);
    try read_discarding(port, header.length, deadline, .log);
    try read_footer(port, header, deadline);

    if (header.ack == false) {
        logger.err("write_rectangle did not ACK!", .{});
        return error.MissingAcknowledge;
    }
}

fn int_slice(comptime T: type, value: T) [@sizeOf(T)]u8 {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    return buf;
}

pub fn swap_buffers(port: std.Io.File) !void {
    try write_command(port, .swap_buffer, "");

    const deadline: Deadline = .from_ms(100);

    const header = try read_header(port, deadline);
    try read_discarding(port, header.length, deadline, .log);
    try read_footer(port, header, deadline);

    if (header.ack == false) {
        logger.err("swap_buffers did not ACK!", .{});
        return error.MissingAcknowledge;
    }
}

fn write_command(port: std.Io.File, cmd: Command, buffer: []const u8) !void {
    logger.debug("=> cmd({t}, {} bytes)", .{ cmd, buffer.len });

    try write_header(port, buffer.len, cmd);
    if (buffer.len > 0) {
        try write_all(port, buffer);
    }
    try write_footer(port, buffer.len);
}

const Command = enum(u7) {
    ping = 0,
    write_buffer = 1,
    swap_buffer = 2,
    update_palette = 3,
    await_vblank = 4,
    write_rectangle = 5,
};
const Header = packed struct(u32) {
    length: u24,
    cmd: Command,
    ack: bool,
};

fn write_header(port: std.Io.File, length: usize, cmd: Command) !void {
    const enc = Header{
        .length = std.math.cast(u24, length) orelse return error.Overflow,
        .cmd = cmd,
        .ack = false,
    };

    var cmd_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &cmd_buf, @bitCast(enc), .little);
    try write_all(port, &cmd_buf);
}

fn write_footer(port: std.Io.File, total_length: usize) !void {
    const overhead = compute_padding(total_length);
    if (overhead > 0) {
        const padding: [4]u8 = @splat(0);
        try write_all(port, padding[0..overhead]);
    }
}

fn read_header(port: std.Io.File, deadline: Deadline) !Header {
    logger.debug("read cmd...", .{});
    var buffer: [4]u8 = undefined;
    try read_all(port, &buffer, deadline);
    const header: Header = @bitCast(std.mem.readInt(u32, &buffer, .little));

    logger.debug("<= rsp({t}, {s}, {} bytes)", .{ header.cmd, if (header.ack) "ack" else "nak", header.length });
    return header;
}

fn read_footer(port: std.Io.File, response: Header, deadline: Deadline) !void {
    const overhead = compute_padding(response.length);
    try read_discarding(port, overhead, deadline, .ignore);
}

fn read_discarding(port: std.Io.File, length: usize, deadline: Deadline, output: enum { ignore, log }) !void {
    var buffer: [8192]u8 = undefined;

    var count: usize = 0;
    while (count < length) {
        try deadline.check();

        const limit = @min(buffer.len, length - count);
        const len = try read(port, buffer[0..limit]);

        if (len > 0 and output == .log) {
            logger.err("unexpected data from device: {x} (\"{f}\")", .{
                buffer[0..len],
                std.zig.fmtString(buffer[0..len]),
            });
        }

        count += len;
    }
}

fn compute_padding(total_length: usize) usize {
    const aligned = std.mem.alignForward(usize, total_length, 4);
    return aligned - total_length;
}

fn write_all(port: std.Io.File, buffer: []const u8) !void {
    // logger.debug("write {d} bytes", .{buffer.len});

    try port.writeStreamingAll(ashet.platform.hosted.io(), buffer);
}

fn read(port: std.Io.File, buffer: []u8) !usize {
    return port.readStreaming(ashet.platform.hosted.io(), &.{buffer}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => err,
    };
}

fn read_all(port: std.Io.File, buffer: []u8, deadline: Deadline) !void {
    // logger.debug("read {d} bytes", .{buffer.len});

    var offset: usize = 0;
    while (offset < buffer.len) {
        try deadline.check();

        const len = try read(port, buffer[offset..]);

        // if (len > 0) {
        //     logger.debug(" .. {x}", .{buffer[offset .. offset + len]});
        // }

        offset += len;
    }
}

const Deadline = struct {
    pub const infinite: Deadline = .{ .end = null, .duration = 0 };

    start: ?std.Io.Timestamp,
    duration: u64,

    pub fn from_ms(ms: u64) Deadline {
        return .{
            .start = std.Io.Clock.awake.now(ashet.platform.hosted.io()),
            .duration = std.time.ns_per_ms * ms,
        };
    }

    pub fn check(deadline: Deadline) !void {
        const start = deadline.start orelse return;

        const now = std.Io.Clock.awake.now(ashet.platform.hosted.io());
        if (start.durationTo(now).nanoseconds >= deadline.duration)
            return error.Timeout;
    }
};
