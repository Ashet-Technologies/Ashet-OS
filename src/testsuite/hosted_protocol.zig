//! Encodes the testsuite side of the hosted driver protocols.

const std = @import("std");
const abi = @import("ashet-abi");

pub const ScreenSize = struct {
    width: u16,
    height: u16,

    pub fn init(width: u16, height: u16) !ScreenSize {
        const size: ScreenSize = .{ .width = width, .height = height };

        // The desktop uses signed mouse coordinates. Bound the allocation as
        // well so a bad profile cannot request a multi-gigabyte frame.
        const max_dimension: u16 = @as(u16, std.math.maxInt(i16)) + 1;
        if (width == 0 or height == 0 or width > max_dimension or height > max_dimension or
            size.pixel_count() > 64 * 1024 * 1024)
        {
            return error.InvalidScreenSize;
        }

        return size;
    }

    pub fn pixel_count(self: ScreenSize) usize {
        return @as(usize, self.width) * self.height;
    }
};

pub const Screen = struct {
    pub const header_size = 12;

    const magic: u32 = 0x5b391cab;
    const version: u16 = 1;
    const published_offset = 10;

    pub fn initialize(header: *[header_size]u8, size: ScreenSize) void {
        @memset(header, 0);
        std.mem.writeInt(u32, header[0..4], magic, .little);
        std.mem.writeInt(u16, header[4..6], version, .little);
        std.mem.writeInt(u16, header[6..8], size.width, .little);
        std.mem.writeInt(u16, header[8..10], size.height, .little);
    }

    pub fn published(header: *const [header_size]u8) bool {
        return header[published_offset] == 1;
    }
};

pub const Axes = struct {
    x: i16,
    y: i16,
};

const InputKind = enum(u8) {
    key = 1,
    motion = 2,
    button = 3,
    scroll = 4,
};

pub const Input = union(InputKind) {
    key: struct { usage: abi.KeyUsageCode, down: bool },
    motion: Axes,
    button: struct { button: abi.MouseButton, down: bool },
    scroll: Axes,

    // Kind, down flag, two 16-bit payload values, two reserved bytes.
    pub const Record = [8]u8;

    pub fn encode(self: Input) Record {
        var record: Record = @splat(0);
        record[0] = @backingInt(std.meta.activeTag(self));

        switch (self) {
            .key => |event| {
                record[1] = @intFromBool(event.down);
                std.mem.writeInt(u16, record[2..4], @backingInt(event.usage), .little);
            },
            .button => |event| {
                record[1] = @intFromBool(event.down);
                std.mem.writeInt(u16, record[2..4], @backingInt(event.button), .little);
            },
            .motion, .scroll => |axes| {
                std.mem.writeInt(i16, record[2..4], axes.x, .little);
                std.mem.writeInt(i16, record[4..6], axes.y, .little);
            },
        }

        return record;
    }
};
