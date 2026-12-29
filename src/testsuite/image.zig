//! Write screenshots in Ashet's opaque ABM bitmap format.

const std = @import("std");
const abi = @import("ashet-abi");
const diagnostics = @import("diagnostics.zig");

/// Owns the backing pixels referenced by the frame.
pub const Capture = struct {
    frame: Frame,
    storage: []u8,

    pub fn deinit(self: Capture, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
    }
};

pub const Frame = union(enum) {
    rgb: Rgb,
    ashet: Ashet,

    fn write_abm(self: Frame, writer: *std.Io.Writer) !void {
        switch (self) {
            .rgb => |rgb| try rgb.write_abm(writer),
            .ashet => |indexed| try indexed.write_abm(writer),
        }
    }
};

pub const Ashet = struct {
    width: u16,
    height: u16,
    pixels: []const u8,

    pub fn write_abm(self: Ashet, writer: *std.Io.Writer) !void {
        std.debug.assert(self.pixels.len == @as(usize, self.width) * self.height);
        try write_header(writer, self.width, self.height);
        try writer.writeAll(self.pixels);
    }
};

pub const Output = struct {
    io: std.Io,
    dir: std.Io.Dir,

    pub fn write(self: Output, path: []const u8, frame: Frame) !void {
        const temporary = ".scratch/screen.abm";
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
            frame.write_abm(&writer.interface) catch |err| {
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

pub const Rgb = struct {
    width: u16,
    height: u16,
    pixels: []const u8,

    pub fn from_ppm(bytes: []const u8) !Rgb {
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

        return .{ .width = width, .height = height, .pixels = bytes[index..] };
    }

    pub fn write_abm(self: Rgb, writer: *std.Io.Writer) !void {
        try write_header(writer, self.width, self.height);

        var index: usize = 0;
        while (index < self.pixels.len) : (index += 3) {
            const rgb = self.pixels[index..][0..3];
            try writer.writeByte(abi.Color.from_rgb(rgb[0], rgb[1], rgb[2]).to_u8());
        }
    }
};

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
