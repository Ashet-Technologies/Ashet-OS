//! Publishes complete guest frames to a shared-memory file.

const std = @import("std");
const ashet = @import("../../main.zig");

const Io = std.Io;
const Color = ashet.abi.Color;
const Externally_Managed_Output = ashet.drivers.video.Externally_Managed_Output;
const Host_SHM_Output = @This();
const logger = std.log.scoped(.hosted);

// Wire layout used by the hosted testsuite: magic, version, width, height,
// first-frame flag, reserved byte, then one Ashet color byte per pixel.
const header_size = 12;
const magic: u32 = 0x5b391cab;
const published_offset = 10;

io: Io,
file: Io.File,
output: Externally_Managed_Output,
published: bool,

pub fn init(screen: *Host_SHM_Output, io: Io, file: Io.File, width: u16, height: u16) !void {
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

    screen.* = .{
        .io = io,
        .file = file,
        .output = try Externally_Managed_Output.init(
            "Hosted Shared Memory Screen",
            width,
            height,
            present,
            screen,
            .allocate,
            false,
            .{
                .allows_partial_update = true,
                .allows_unsynchronized_present = false,
                .allows_synchronized_present = true,
                .allows_nonpresenting_upload = true,
            },
        ),
        .published = header[published_offset] == 1,
    };
    @memset(screen.output.backbuffer.?, Color.black);
}

fn present(
    context: ?*anyopaque,
    _: ashet.abi.Rectangle,
    _: []const Color,
    _: usize,
    mode: ashet.abi.video.PresentMode,
) void {
    const screen: *Host_SHM_Output = @ptrCast(@alignCast(context.?));
    switch (mode) {
        .dont_care => {},
        .immediate, .vblank => screen.publish() catch |err| {
            logger.err("could not publish shared screen: {t}", .{err});
            std.process.exit(1);
        },
    }
}

fn publish(screen: *Host_SHM_Output) !void {
    // The runner holds a shared lock only for the in-memory snapshot.
    const file = screen.file;
    try file.lock(screen.io, .exclusive);
    defer file.unlock(screen.io);

    try file.writePositionalAll(screen.io, std.mem.sliceAsBytes(screen.output.backbuffer.?), header_size);
    if (!screen.published) {
        // The first complete frame is now available to the reader.
        try file.writePositionalAll(screen.io, &.{1}, published_offset);
        screen.published = true;
    }
}
