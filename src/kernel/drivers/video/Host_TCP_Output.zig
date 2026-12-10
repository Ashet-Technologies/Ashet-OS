//! Streams complete frames to a hosted TCP video client.

const std = @import("std");
const ashet = @import("../../main.zig");
const TcpStream = @import("../../port/hosted/tcp.zig").Stream;

const Io = std.Io;
const Color = ashet.abi.Color;
const Driver = ashet.drivers.Driver;
const Output = @This();

stream: TcpStream,
width: u16,
height: u16,
framebuffer: []align(ashet.memory.page_size) Color,

driver: Driver = .{
    .name = "Hosted TCP Screen",
    .class = .{ .video = .{
        .get_properties_fn = get_properties,
        .flush_fn = flush,
    } },
},

/// Connects the display and allocates its framebuffer.
pub fn init(output: *Output, io: Io, allocator: std.mem.Allocator, width: u16, height: u16, endpoint: Io.net.IpAddress) !void {
    const pixel_count = @as(usize, width) * height;
    const max_dimension: u16 = @as(u16, std.math.maxInt(i16)) + 1;
    if (width == 0 or height == 0 or width > max_dimension or height > max_dimension or pixel_count > 64 * 1024 * 1024) {
        return error.InvalidScreenSize;
    }

    var stream = try TcpStream.connect(io, endpoint, .blocking);
    errdefer stream.close();

    const framebuffer = try allocator.alignedAlloc(Color, .fromByteUnits(ashet.memory.page_size), pixel_count);
    @memset(framebuffer, Color.black);

    output.* = .{
        .stream = stream,
        .width = width,
        .height = height,
        .framebuffer = framebuffer,
    };
}

fn get_properties(driver: *Driver) ashet.video.DeviceProperties {
    const output: *Output = @fieldParentPtr("driver", driver);
    return .{
        .stride = output.width,
        .video_memory = output.framebuffer,
        .video_memory_mapping = .buffered,
        .resolution = .{ .width = output.width, .height = output.height },
    };
}

fn flush(driver: *Driver) void {
    const output: *Output = @fieldParentPtr("driver", driver);
    if (!output.stream.is_open())
        return;
    output.write_frame() catch |err| {
        output.stream.close();
        std.log.scoped(.hosted).warn("TCP video stopped: {t}", .{err});
    };
}

fn write_frame(output: *const Output) !void {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u16, header[0..2], output.width, .little);
    std.mem.writeInt(u16, header[2..4], output.height, .little);
    try output.stream.write_all(&header);
    try output.stream.write_all(std.mem.sliceAsBytes(output.framebuffer));
}
