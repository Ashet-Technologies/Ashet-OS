//! Durations shared by the testsuite CLI and scripts, stored in milliseconds.

const std = @import("std");

pub const Duration = enum(u32) {
    zero = 0,
    _,

    pub fn from_milliseconds(value: u32) Duration {
        return @fromBackingInt(@intCast(value));
    }

    pub fn milliseconds(self: Duration) u32 {
        return @backingInt(self);
    }

    /// Parses a duration-shaped argument, leaving other strings for console matching.
    pub fn parse_literal(text: []const u8) error{InvalidDuration}!?Duration {
        if (!std.mem.endsWith(u8, text, "s"))
            return null;

        const suffix_len: usize = if (std.mem.endsWith(u8, text, "ms")) 2 else 1;
        const digits = text[0 .. text.len - suffix_len];
        if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null)
            return null;

        return try parse(text);
    }

    pub fn parse(text: []const u8) error{InvalidDuration}!Duration {
        if (!std.mem.endsWith(u8, text, "s")) {
            return error.InvalidDuration;
        }

        const in_milliseconds = std.mem.endsWith(u8, text, "ms");
        const suffix_len: usize = if (in_milliseconds)
            2
        else
            1;
        const digits = text[0 .. text.len - suffix_len];
        if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null) {
            return error.InvalidDuration;
        }

        const value = std.fmt.parseInt(u32, digits, 10) catch return error.InvalidDuration;
        if (in_milliseconds) {
            return .from_milliseconds(value);
        }

        const millis = std.math.mul(u32, value, 1000) catch return error.InvalidDuration;
        return .from_milliseconds(millis);
    }
};
