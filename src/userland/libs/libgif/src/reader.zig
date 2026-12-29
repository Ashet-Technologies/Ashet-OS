//! Decodes a single indexed GIF image into the Ashet system palette.

const std = @import("std");
const gif = @import("gif.zig");
const Color = @import("ashet-abi").Color;
const Reader = std.Io.Reader;

/// Reads a single opaque image. The caller owns the returned bitmap.
pub fn read(allocator: std.mem.Allocator, reader: *Reader) !gif.Bitmap {
    const header = try reader.takeArray(6);
    if (!std.mem.eql(u8, header, "GIF87a") and !std.mem.eql(u8, header, "GIF89a"))
        return error.InvalidGif;

    const width = try reader.takeInt(u16, .little);
    const height = try reader.takeInt(u16, .little);
    if (width == 0 or height == 0)
        return error.InvalidImageSize;

    const flags = try reader.takeByte();
    const background = try reader.takeByte();
    _ = try reader.takeByte(); // Pixel aspect ratio.
    var global: [256]Color = undefined;
    const palette = try read_palette(reader, flags, &global);

    var bitmap: ?gif.Bitmap = null;
    errdefer if (bitmap) |image| image.deinit(allocator);
    while (true) {
        switch (try reader.takeByte()) {
            0x3b => return bitmap orelse error.InvalidGif,
            0x21 => switch (try reader.takeByte()) {
                0xf9 => {
                    if (try reader.takeByte() != 4)
                        return error.InvalidGif;
                    if (try reader.takeByte() & 1 != 0)
                        return error.TransparentGif;
                    try reader.discardAll(3);
                    if (try reader.takeByte() != 0)
                        return error.InvalidGif;
                },
                0xfe, 0xff => try skip_blocks(reader),
                else => return error.UnsupportedGifExtension,
            },
            0x2c => {
                if (bitmap != null)
                    return error.AnimatedGif;

                const left = try reader.takeInt(u16, .little);
                const top = try reader.takeInt(u16, .little);
                const w = try reader.takeInt(u16, .little);
                const h = try reader.takeInt(u16, .little);
                if (w == 0 or h == 0 or @as(usize, left) + w > width or @as(usize, top) + h > height)
                    return error.InvalidImageSize;

                const descriptor = try reader.takeByte();
                var local: [256]Color = undefined;
                const table = if (descriptor & 0x80 != 0)
                    try read_palette(reader, descriptor, &local)
                else
                    palette;
                if (table.len == 0)
                    return error.MissingGifPalette;

                const pixels = try allocator.alloc(Color, @as(usize, width) * height);
                bitmap = .{ .width = width, .height = height, .pixels = pixels };
                if (w != width or h != height) {
                    if (background >= palette.len)
                        return error.InvalidGif;
                    @memset(pixels, palette[background]);
                }

                var output: Output = .{
                    .pixels = pixels[@as(usize, top) * width + left ..],
                    .stride = width,
                    .width = w,
                    .height = h,
                    .palette = table,
                    .interlaced = descriptor & 0x40 != 0,
                };
                try decode(reader, &output);
            },
            else => return error.InvalidGif,
        }
    }
}

fn read_palette(reader: *Reader, flags: u8, buffer: *[256]Color) ![]const Color {
    if (flags & 0x80 == 0)
        return &.{};

    const count = @as(usize, 2) << @as(u3, @truncate(flags));
    for (buffer[0..count]) |*entry| {
        entry.* = gif.palette_color((try reader.takeArray(3)).*) orelse return error.NonAshetPalette;
    }
    return buffer[0..count];
}

fn skip_blocks(reader: *Reader) !void {
    while (true) {
        const size = try reader.takeByte();
        if (size == 0)
            return;
        try reader.discardAll(size);
    }
}

const Output = struct {
    pixels: []Color,
    stride: usize,
    width: usize,
    height: usize,
    palette: []const Color,
    interlaced: bool,
    x: usize = 0,
    y: usize = 0,
    pass: usize = 0,

    fn put(self: *Output, index: u8) !void {
        if (self.y >= self.height or index >= self.palette.len)
            return error.InvalidGif;
        self.pixels[self.y * self.stride + self.x] = self.palette[index];
        self.x += 1;
        if (self.x < self.width)
            return;

        self.x = 0;
        if (!self.interlaced) {
            self.y += 1;
            return;
        }

        const starts = [_]usize{ 0, 4, 2, 1 };
        const steps = [_]usize{ 8, 8, 4, 2 };
        self.y += steps[self.pass];
        while (self.y >= self.height and self.pass + 1 < starts.len) {
            self.pass += 1;
            self.y = starts[self.pass];
        }
    }
};

// Codes are packed least-significant bit first, across sub-block boundaries.
const Code_Reader = struct {
    reader: *Reader,
    remaining: u8 = 0,
    bits: u32 = 0,
    count: u5 = 0,

    fn next(self: *Code_Reader, width: u5) !u16 {
        while (self.count < width) {
            if (self.remaining == 0) {
                self.remaining = try self.reader.takeByte();
                if (self.remaining == 0)
                    return error.InvalidGif;
            }
            self.bits |= @as(u32, try self.reader.takeByte()) << self.count;
            self.count += 8;
            self.remaining -= 1;
        }
        const code = self.bits & ((@as(u32, 1) << width) - 1);
        self.bits >>= width;
        self.count -= width;
        return @intCast(code);
    }
};

fn decode(reader: *Reader, output: *Output) !void {
    const minimum = try reader.takeByte();
    if (minimum < 2 or minimum > 8)
        return error.InvalidGif;

    const clear = @as(u16, 1) << @intCast(minimum);
    const end = clear + 1;
    var stream: Code_Reader = .{ .reader = reader };
    var width: u5 = @intCast(minimum + 1);
    var next = end + 1;
    var previous: ?u16 = null;

    // Each entry extends an earlier string by one byte. Walk backwards
    // through the prefixes, then emit the expanded string in reverse.
    var prefix: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var stack: [4096]u8 = undefined;
    var first: u8 = undefined;
    while (true) {
        const code = try stream.next(width);
        if (code == clear) {
            width = @intCast(minimum + 1);
            next = end + 1;
            previous = null;
            continue;
        }
        if (code == end)
            break;
        if (code > next)
            return error.InvalidGif;

        var current = code;
        var len: usize = 0;
        if (code == next) {
            // The encoder referenced the string we are about to add.
            current = previous orelse return error.InvalidGif;
            stack[len] = first;
            len += 1;
        }
        while (current >= clear) {
            stack[len] = suffix[current];
            len += 1;
            current = prefix[current];
        }
        first = @intCast(current);
        try output.put(first);
        while (len > 0) {
            len -= 1;
            try output.put(stack[len]);
        }

        if (previous) |prev| {
            if (next < 4096) {
                prefix[next] = prev;
                suffix[next] = first;
                next += 1;
                if (width < 12 and next == @as(u16, 1) << @intCast(width)) {
                    width += 1;
                }
            }
        }
        previous = code;
    }

    if (output.y < output.height)
        return error.InvalidGif;
    try reader.discardAll(stream.remaining);
    try skip_blocks(reader);
}
