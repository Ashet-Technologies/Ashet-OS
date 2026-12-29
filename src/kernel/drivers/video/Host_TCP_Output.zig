//! Streams complete frames to a hosted TCP video client.

const std = @import("std");
const ashet = @import("../../main.zig");
const TcpStream = @import("../../port/hosted/tcp.zig").Stream;

const Io = std.Io;
const Color = ashet.abi.Color;
const Rectangle = ashet.abi.Rectangle;
const PresentMode = ashet.abi.video.PresentMode;
const Driver = ashet.drivers.Driver;
const Externally_Managed_Output = ashet.drivers.video.Externally_Managed_Output;
const Hosted_TCP_Output = @This();

stream: TcpStream,
output: Externally_Managed_Output,

/// Connects the display and allocates its framebuffer.
pub fn init(output: *Hosted_TCP_Output, io: Io, allocator: std.mem.Allocator, width: u16, height: u16, endpoint: Io.net.IpAddress) !void {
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
        .output = try Externally_Managed_Output.init(
            "Hosted TCP Remote Screen",
            width,
            height,
            present,
            output,
            .allocate,
            false,
            .{
                .allows_partial_update = true,
                .allows_unsynchronized_present = false,
                .allows_synchronized_present = true,
                .allows_nonpresenting_upload = true,
            },
        ),
    };
}

fn get_properties(driver: *Driver) ashet.video.DeviceProperties {
    const output: *Hosted_TCP_Output = @fieldParentPtr("driver", driver);
    return .{
        .stride = output.width,
        .video_memory = output.framebuffer,
        .video_memory_mapping = .buffered,
        .resolution = .{ .width = output.width, .height = output.height },

        .flags = .{
            .allows_partial_update = true,
            .allows_unsynchronized_present = true,
            .allows_synchronized_present = false,
            .allows_nonpresenting_upload = false,
        },
    };
}

fn present(
    context: ?*anyopaque,
    _: ashet.abi.Rectangle,
    _: []const Color,
    _: usize,
    mode: ashet.abi.video.PresentMode,
) void {
    const screen: *Hosted_TCP_Output = @ptrCast(@alignCast(context.?));

    if (!screen.stream.is_open())
        return;

    switch (mode) {
        .dont_care => {},
        .immediate, .vblank => screen.write_frame() catch |err| {
            screen.stream.close();
            std.log.scoped(.hosted).warn("TCP video stopped: {t}", .{err});
        },
    }
}

fn write_frame(output: *const Hosted_TCP_Output) !void {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u16, header[0..2], output.output.width, .little);
    std.mem.writeInt(u16, header[2..4], output.output.height, .little);
    try output.stream.write_all(&header);
    try output.stream.write_all(@ptrCast(output.output.backbuffer.?));
}
