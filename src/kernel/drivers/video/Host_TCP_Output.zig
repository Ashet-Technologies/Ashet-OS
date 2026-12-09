//! Streams complete frames to a hosted TCP video client.

const std = @import("std");
const ashet = @import("../../main.zig");
const TcpStream = @import("../../port/hosted/tcp.zig").Stream;

const Io = std.Io;
const Color = ashet.abi.Color;
const Driver = ashet.drivers.Driver;
const Output = @This();

io: Io,
stream: ?TcpStream,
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

pub fn init(output: *Output, io: Io, allocator: std.mem.Allocator, width: u16, height: u16, endpoint: Io.net.IpAddress) !void {
    const pixel_count = @as(usize, width) * height;
    const max_dimension: u16 = @as(u16, std.math.maxInt(i16)) + 1;
    if (width == 0 or height == 0 or width > max_dimension or height > max_dimension or pixel_count > 64 * 1024 * 1024) {
        return error.InvalidScreenSize;
    }

    const stream = try TcpStream.connect(io, endpoint);
    errdefer stream.close(io);

    const framebuffer = try allocator.alignedAlloc(Color, .fromByteUnits(ashet.memory.page_size), pixel_count);
    @memset(framebuffer, Color.black);

    output.* = .{
        .io = io,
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
    const stream = output.stream orelse return;
    output.write_frame(stream) catch |err| {
        stream.close(output.io);
        output.stream = null;
        std.log.scoped(.hosted).warn("TCP video stopped: {t}", .{err});
    };
}

fn write_frame(output: *const Output, stream: TcpStream) !void {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u16, header[0..2], output.width, .little);
    std.mem.writeInt(u16, header[2..4], output.height, .little);
    try stream.write_all(output.io, &header);
    try stream.write_all(output.io, std.mem.sliceAsBytes(output.framebuffer));
}
