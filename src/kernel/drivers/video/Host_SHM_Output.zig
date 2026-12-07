//! Publishes complete guest frames to a shared-memory file.

const std = @import("std");
const ashet = @import("../../main.zig");

const Io = std.Io;
const Color = ashet.abi.Color;
const Driver = ashet.drivers.Driver;
const Host_SHM_Output = @This();
const logger = std.log.scoped(.hosted);

// Wire layout used by the hosted testsuite: magic, version, width, height,
// first-frame flag, reserved byte, then one Ashet color byte per pixel.
const header_size = 12;
const magic: u32 = 0x5b391cab;
const published_offset = 10;

io: Io,
file: Io.File,
framebuffer: []align(ashet.memory.page_size) Color,
width: u16,
height: u16,
published: bool,

driver: Driver = .{
    .name = "Hosted Shared Memory Screen",
    .class = .{ .video = .{
        .get_properties_fn = get_properties,
        .flush_fn = flush,
    } },
},

pub fn init(io: Io, allocator: std.mem.Allocator, file: Io.File, width: u16, height: u16) !Host_SHM_Output {
    const max_dimension: u16 = @as(u16, std.math.maxInt(i16)) + 1;
    const pixel_count = @as(usize, width) * height;
    if (width == 0 or height == 0 or width > max_dimension or height > max_dimension or
        pixel_count > 64 * 1024 * 1024)
    {
        return error.InvalidScreenSize;
    }

    const len = header_size + pixel_count;
    const file_len = try file.length(io);
    if (file_len != len) {
        return error.InvalidScreenLength;
    }

    var header: [header_size]u8 = undefined;
    const header_len = try file.readPositionalAll(io, &header, 0);
    if (header_len != header.len or
        std.mem.readInt(u32, header[0..4], .little) != magic or
        std.mem.readInt(u16, header[4..6], .little) != 1 or
        std.mem.readInt(u16, header[6..8], .little) != width or
        std.mem.readInt(u16, header[8..10], .little) != height or
        header[published_offset] > 1 or header[11] != 0)
    {
        return error.InvalidScreenHeader;
    }

    const framebuffer = try allocator.alignedAlloc(
        Color,
        .fromByteUnits(ashet.memory.page_size),
        pixel_count,
    );
    @memset(framebuffer, Color.black);

    return .{
        .io = io,
        .file = file,
        .framebuffer = framebuffer,
        .width = width,
        .height = height,
        .published = header[published_offset] == 1,
    };
}

fn get_properties(driver: *Driver) ashet.video.DeviceProperties {
    const screen: *Host_SHM_Output = @alignCast(@fieldParentPtr("driver", driver));
    return .{
        .stride = screen.width,
        .video_memory = screen.framebuffer,
        .video_memory_mapping = .buffered,
        .resolution = .{ .width = screen.width, .height = screen.height },
    };
}

fn flush(driver: *Driver) void {
    const screen: *Host_SHM_Output = @alignCast(@fieldParentPtr("driver", driver));
    screen.publish() catch |err| {
        logger.err("could not publish shared screen: {t}", .{err});
        std.process.exit(1);
    };
}

fn publish(screen: *Host_SHM_Output) !void {
    // The runner holds a shared lock only for the in-memory snapshot.
    const file = screen.file;
    try file.lock(screen.io, .exclusive);
    defer file.unlock(screen.io);

    try file.writePositionalAll(screen.io, std.mem.sliceAsBytes(screen.framebuffer), header_size);
    if (!screen.published) {
        // The first complete frame is now available to the reader.
        try file.writePositionalAll(screen.io, &.{1}, published_offset);
        screen.published = true;
    }
}
