//! Capture, load and compare opaque images in the Ashet system palette.

const std = @import("std");
const abi = @import("ashet-abi");
const gif = @import("libgif");
const diagnostics = @import("diagnostics.zig");

/// Owns the backing pixels referenced by the frame.
pub const Capture = struct {
    frame: Ashet,
    storage: []u8,

    /// Releases the allocation backing the frame.
    pub fn deinit(self: Capture, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
    }
};

/// Image formats understood by screen captures and assertions.
pub const Format = enum {
    abm,
    gif,

    /// Selects the codec from the file extension.
    pub fn from_path(path: []const u8) !Format {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".abm"))
            return .abm;
        if (std.ascii.eqlIgnoreCase(ext, ".gif"))
            return .gif;
        return error.UnsupportedImageFormat;
    }
};

/// Reads an opaque reference relative to the entry script.
pub fn read_reference(allocator: std.mem.Allocator, io: std.Io, script_dir: []const u8, path: []const u8) !Capture {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
        return error.InvalidReferencePath;
    const format = try Format.from_path(path);
    const filename = try std.fs.path.join(allocator, &.{ script_dir, path });
    defer allocator.free(filename);
    const file = try std.Io.Dir.cwd().openFile(io, filename, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var stream = file.readerStreaming(io, &buffer);
    const reader = &stream.interface;

    switch (format) {
        .gif => {
            const bitmap = try gif.read(allocator, reader);
            const bytes = std.mem.sliceAsBytes(bitmap.pixels);
            return .{
                .frame = .{ .width = bitmap.width, .height = bitmap.height, .pixels = bytes },
                .storage = bytes,
            };
        },
        .abm => {
            if (try reader.takeInt(u32, .little) != 0x48198b74)
                return error.InvalidAbm;
            const width = try reader.takeInt(u16, .little);
            const height = try reader.takeInt(u16, .little);
            if (width == 0 or height == 0)
                return error.InvalidImageSize;
            if (try reader.takeInt(u32, .little) != 0)
                return error.UnsupportedAbm;

            const pixels = try allocator.alloc(u8, @as(usize, width) * height);
            errdefer allocator.free(pixels);
            try reader.readSliceAll(pixels);
            if (reader.peekByte()) |_| {
                return error.InvalidAbm;
            } else |err| switch (err) {
                error.EndOfStream => {},
                else => return err,
            }
            return .{
                .frame = .{ .width = width, .height = height, .pixels = pixels },
                .storage = pixels,
            };
        },
    }
}

/// A zero-based pixel position relative to the top-left corner of an image.
pub const Position = struct {
    x: u16,
    y: u16,
};

/// A nonempty, densely packed image of Ashet palette indices.
pub const Ashet = struct {
    width: u16,
    height: u16,
    pixels: []const u8,

    /// Returns the top-left position of the first exact match in row-major order.
    pub fn find(self: Ashet, needle: Ashet) ?Position {
        if (needle.width > self.width or needle.height > self.height)
            return null;

        const stride: usize = self.width;
        const width: usize = needle.width;
        for (0..@as(usize, self.height) - needle.height + 1) |y| {
            const row = self.pixels[y * stride ..][0..stride];
            var start: usize = 0;
            while (std.mem.indexOfPos(u8, row, start, needle.pixels[0..width])) |x| {
                for (1..needle.height) |dy| {
                    const actual = self.pixels[(y + dy) * stride + x ..][0..width];
                    const expected = needle.pixels[dy * width ..][0..width];
                    if (!std.mem.eql(u8, actual, expected))
                        break;
                } else {
                    return .{ .x = @intCast(x), .y = @intCast(y) };
                }
                start = x + 1;
            }
        }
        return null;
    }

    fn write(self: Ashet, format: Format, writer: *std.Io.Writer) !void {
        switch (format) {
            .abm => try self.write_abm(writer),
            .gif => try gif.write(writer, self.width, self.height, std.mem.bytesAsSlice(abi.Color, self.pixels)),
        }
    }

    /// Writes the opaque ABM header followed by unmodified palette indices.
    pub fn write_abm(self: Ashet, writer: *std.Io.Writer) !void {
        std.debug.assert(self.pixels.len == @as(usize, self.width) * self.height);
        try write_header(writer, self.width, self.height);
        try writer.writeAll(self.pixels);
    }
};

pub const Output = struct {
    io: std.Io,
    dir: std.Io.Dir,

    /// Publishes a complete capture inside the run directory.
    pub fn write(self: Output, path: []const u8, format: Format, frame: Ashet) !void {
        const temporary = ".scratch/screen.tmp";
        defer self.dir.deleteFile(self.io, temporary) catch {};

        // Close the capture before publishing it so the final path only holds
        // a complete screenshot.
        {
            const file = self.dir.createFile(self.io, temporary, .{}) catch |err| {
                return diagnostics.path_error("create temporary screenshot", temporary, err);
            };
            defer file.close(self.io);

            var buffer: [4096]u8 = undefined;
            var writer = file.writerStreaming(self.io, &buffer);
            frame.write(format, &writer.interface) catch |err| {
                return diagnostics.path_error("write temporary screenshot", temporary, err);
            };
            writer.interface.flush() catch |err| {
                return diagnostics.path_error("flush temporary screenshot", temporary, err);
            };
        }

        if (std.fs.path.dirname(path)) |parent| {
            self.dir.createDirPath(self.io, parent) catch |err| {
                return diagnostics.path_error("create screenshot directory", parent, err);
            };
        }

        self.dir.rename(temporary, self.dir, path, self.io) catch |err| {
            return diagnostics.path_error("publish screenshot", path, err);
        };
    }
};

/// Compacts a P6 screenshot to Ashet indices in its original allocation.
pub fn from_ppm(bytes: []u8) !Ashet {
    var index: usize = 0;

    const magic = try word(bytes, &index);
    if (!std.mem.eql(u8, magic, "P6")) {
        return error.InvalidPpm;
    }

    const width = std.fmt.parseInt(u16, try word(bytes, &index), 10) catch return error.InvalidPpm;
    const height = std.fmt.parseInt(u16, try word(bytes, &index), 10) catch return error.InvalidPpm;
    if (width == 0 or height == 0) {
        return error.InvalidPpm;
    }

    const max_value = try word(bytes, &index);
    if (!std.mem.eql(u8, max_value, "255")) {
        return error.InvalidPpm;
    }

    // Read only the header separator. The first pixel can itself have a
    // whitespace byte value.
    if (index >= bytes.len or !std.ascii.isWhitespace(bytes[index])) {
        return error.InvalidPpm;
    }
    if (bytes[index] == '\r' and index + 1 < bytes.len and bytes[index + 1] == '\n') {
        index += 1;
    }
    index += 1;

    const len = std.math.mul(usize, @as(usize, width) * height, 3) catch return error.InvalidPpm;
    if (bytes.len - index != len) {
        return error.InvalidPpm;
    }

    const pixels = bytes[0 .. len / 3];
    for (pixels) |*pixel| {
        const rgb = bytes[index..][0..3];
        pixel.* = abi.Color.from_rgb(rgb[0], rgb[1], rgb[2]).to_u8();
        index += 3;
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn write_header(writer: *std.Io.Writer, width: u16, height: u16) !void {
    try writer.writeInt(u32, 0x48198b74, .little);
    try writer.writeInt(u16, width, .little);
    try writer.writeInt(u16, height, .little);
    try writer.writeAll(&.{ 0, 0, 0, 0 });
}

fn word(bytes: []const u8, index: *usize) ![]const u8 {
    while (index.* < bytes.len) {
        const c = bytes[index.*];
        if (c == '#') {
            while (index.* < bytes.len and bytes[index.*] != '\n') {
                index.* += 1;
            }
        } else if (std.ascii.isWhitespace(c)) {
            index.* += 1;
        } else {
            break;
        }
    }

    const start = index.*;
    while (index.* < bytes.len and !std.ascii.isWhitespace(bytes[index.*]) and bytes[index.*] != '#') {
        index.* += 1;
    }

    if (start == index.*) {
        return error.InvalidPpm;
    }

    return bytes[start..index.*];
}

/// Validates a screenshot path relative to the run's artifact directory.
pub fn validate_path(path: []const u8) !void {
    // Output paths are relative to the run directory and share it with the
    // runner's logs and scratch files.
    if (path.len == 0 or std.mem.indexOfAny(u8, path, ":\\\x00") != null) {
        return error.InvalidScreenshotPath;
    }

    var parts = std.mem.splitScalar(u8, path, '/');
    const first = parts.first();
    if (std.mem.eql(u8, first, "console.log") or std.mem.eql(u8, first, "qemu.log") or std.mem.eql(u8, first, ".scratch")) {
        return error.InvalidScreenshotPath;
    }

    if (first.len == 0 or std.mem.eql(u8, first, ".") or std.mem.eql(u8, first, "..")) {
        return error.InvalidScreenshotPath;
    }
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            return error.InvalidScreenshotPath;
        }
    }
}
