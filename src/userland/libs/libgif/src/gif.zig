//! Indexed GIFs using the Ashet system palette.

const std = @import("std");
const Color = @import("ashet-abi").Color;
const Writer = std.Io.Writer;

/// An owned, opaque image in row-major order.
pub const Bitmap = struct {
    width: u16,
    height: u16,
    pixels: []Color,

    /// Releases the pixels using the allocator passed to read.
    pub fn deinit(self: Bitmap, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

/// Reads one opaque GIF87a or GIF89a image and remaps its palette to Ashet colors.
pub const read = @import("reader.zig").read;

const palette = blk: {
    @setEvalBranchQuota(20_000);
    var colors: [256][3]u8 = undefined;
    for (&colors, 0..) |*entry, index| {
        const rgb = Color.from_u8(@intCast(index)).to_rgb888();
        entry.* = .{ rgb.r, rgb.g, rgb.b };
    }
    break :blk colors;
};

/// Looks up an exact palette entry without quantizing the source color.
pub fn palette_color(rgb: [3]u8) ?Color {
    for (&palette, 0..) |*entry, index| {
        if (std.mem.eql(u8, entry, &rgb))
            return .from_u8(@intCast(index));
    }
    return null;
}

/// Writes one full image to a new or truncated file.
pub fn write_to_file_path(dir: std.Io.Dir, io: std.Io, path: []const u8, width: u16, height: u16, pixels: []const Color) !void {
    const file = try dir.createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try write_to_file(file, io, width, height, pixels);
}

/// Streams one full image to an open file owned by the caller.
pub fn write_to_file(file: std.Io.File, io: std.Io, width: u16, height: u16, pixels: []const Color) !void {
    var buffer: [8192]u8 = undefined;
    var file_writer = file.writerStreaming(io, &buffer);
    try write(&file_writer.interface, width, height, pixels);
}

/// Writes one full image and flushes the writer.
pub fn write(writer: *Writer, width: u16, height: u16, pixels: []const Color) !void {
    var encoder = try GIF_Encoder.start(writer, width, height, 0);
    try encoder.add_frame(pixels);
    try encoder.end();
}

/// A forward-only GIF89a encoder for full-size Ashet frames.
pub const GIF_Encoder = struct {
    writer: *Writer,
    width: u16,
    height: u16,
    delay_cs: u16,

    /// Starts a looping GIF with a frame delay in hundredths of a second.
    pub fn start(writer: *Writer, width: u16, height: u16, delay_cs: u16) !GIF_Encoder {
        if (width == 0 or height == 0)
            return error.InvalidImageSize;

        try writer.writeAll("GIF89a");
        try writer.writeInt(u16, width, .little);
        try writer.writeInt(u16, height, .little);
        try writer.writeAll(&.{ 0xf7, 0, 0 }); // Global 256-color table.
        try writer.writeAll(std.mem.asBytes(&palette));
        try writer.writeAll("\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00");

        return .{ .writer = writer, .width = width, .height = height, .delay_cs = delay_cs };
    }

    /// Appends exactly width × height pixels in row-major order.
    pub fn add_frame(self: GIF_Encoder, pixels: []const Color) !void {
        if (pixels.len != @as(usize, self.width) * self.height)
            return error.InvalidImageSize;

        const writer = self.writer;
        // Graphic control extension with no transparency or disposal.
        try writer.writeAll("\x21\xf9\x04\x00");
        try writer.writeInt(u16, self.delay_cs, .little);
        try writer.writeAll("\x00\x00");

        // Full frame at the origin, using the global color table.
        try writer.writeAll("\x2c\x00\x00\x00\x00");
        try writer.writeInt(u16, self.width, .little);
        try writer.writeInt(u16, self.height, .little);
        try writer.writeAll(&.{ 0, 8 });

        // Reset before the dictionary grows to 10-bit codes. This keeps
        // literal encoding allocation-free, even for long animations.
        var stream: Code_Writer = .{ .writer = writer };
        for (pixels, 0..) |pixel, index| {
            if (index % 250 == 0) {
                try stream.emit(256);
            }
            try stream.emit(pixel.to_u8());
        }
        try stream.emit(257);
        if (stream.count != 0) {
            try stream.put(@truncate(stream.bits));
        }
        if (stream.len != 0) {
            try stream.flush();
        }
        try writer.writeByte(0);
    }

    /// Writes the trailer and flushes the underlying stream.
    pub fn end(self: GIF_Encoder) !void {
        try self.writer.writeByte(0x3b);
        try self.writer.flush();
    }
};

const Code_Writer = struct {
    writer: *Writer,
    block: [255]u8 = undefined,
    len: u8 = 0,
    bits: u16 = 0,
    count: u4 = 0,

    fn emit(self: *Code_Writer, code: u9) !void {
        self.bits |= @as(u16, code) << self.count;
        try self.put(@truncate(self.bits));
        self.bits >>= 8;
        self.count += 1;
        if (self.count == 8) {
            try self.put(@truncate(self.bits));
            self.bits = 0;
            self.count = 0;
        }
    }

    fn put(self: *Code_Writer, byte: u8) !void {
        self.block[self.len] = byte;
        self.len += 1;
        if (self.len == self.block.len) {
            try self.flush();
        }
    }

    fn flush(self: *Code_Writer) !void {
        try self.writer.writeByte(self.len);
        try self.writer.writeAll(self.block[0..self.len]);
        self.len = 0;
    }
};

test "round trip every Ashet color across LZW resets and sub-block boundaries" {
    var pixels: [512]Color = undefined;
    for (&pixels, 0..) |*pixel, i| {
        pixel.* = .from_u8(@truncate(i));
    }

    var buffer: [2048]u8 = undefined;
    var writer = Writer.fixed(&buffer);
    try write(&writer, 32, 16, &pixels);

    var reader = std.Io.Reader.fixed(writer.buffered());
    const bitmap = try read(std.testing.allocator, &reader);
    defer bitmap.deinit(std.testing.allocator);

    try std.testing.expectEqual(32, bitmap.width);
    try std.testing.expectEqual(16, bitmap.height);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&pixels), std.mem.sliceAsBytes(bitmap.pixels));
}

test "read an interlaced, compressed two-color GIF from ImageMagick" {
    const data = "GIF89a\x0c\x00\x0a\x00\xf0\x01\x00\x00\x00\x00\xff\xff\xff" ++
        "\x21\xf9\x04\x00\x00\x00\x00\x00\x2c\x00\x00\x00\x00\x0c\x00\x0a\x00\x40\x02\x12" ++
        "\x0c\x60\x78\xa9\x9d\xfc\x96\x8c\xae\x5a\x69\x03\xa5\x19\x77\xb4\x61\x05\x00\x3b";
    var reader = std.Io.Reader.fixed(data);
    const bitmap = try read(std.testing.allocator, &reader);
    defer bitmap.deinit(std.testing.allocator);
    for (bitmap.pixels, 0..) |pixel, i| {
        const expected: u8 = if ((i % 12 + i / 12) % 3 == 0) 63 else 0;
        try std.testing.expectEqual(expected, pixel.to_u8());
    }
}

test "animated output preserves the delay and cannot be used as a static reference" {
    var buffer: [1024]u8 = undefined;
    var writer = Writer.fixed(&buffer);
    const encoder = try GIF_Encoder.start(&writer, 1, 1, 17);
    try encoder.add_frame(&.{.from_u8(0)});
    try encoder.add_frame(&.{.from_u8(63)});
    try encoder.end();

    try std.testing.expectEqual(2, std.mem.count(u8, writer.buffered(), "\x21\xf9\x04\x00\x11\x00\x00\x00"));
    var reader = std.Io.Reader.fixed(writer.buffered());
    try std.testing.expectError(error.AnimatedGif, read(std.testing.allocator, &reader));
}

test "remap a reordered local palette and reject invalid GIFs" {
    const header = "GIF87a\x01\x00\x01\x00\x00\x00\x00";
    const descriptor = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x80";
    const table = "\xff\xff\xff\x00\x00\x00";
    const image = descriptor ++ table ++ "\x02\x02\x44\x01\x00";
    var reader = std.Io.Reader.fixed(header ++ image ++ ";");
    const bitmap = try read(std.testing.allocator, &reader);
    defer bitmap.deinit(std.testing.allocator);
    try std.testing.expectEqual(63, bitmap.pixels[0].to_u8());

    reader = .fixed(header ++ descriptor ++ "\xff\xff\xff\x01\x02\x03" ++ "\x02\x02\x44\x01\x00;");
    try std.testing.expectError(error.NonAshetPalette, read(std.testing.allocator, &reader));
    reader = .fixed(header ++ "\x21\xf9\x04\x01\x00\x00\x00\x00" ++ image ++ ";");
    try std.testing.expectError(error.TransparentGif, read(std.testing.allocator, &reader));
    reader = .fixed(header ++ image);
    try std.testing.expectError(error.EndOfStream, read(std.testing.allocator, &reader));
    reader = .fixed(header ++ descriptor ++ table ++ "\x02\x01\x3c\x00;");
    try std.testing.expectError(error.InvalidGif, read(std.testing.allocator, &reader));
}
