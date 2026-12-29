//! Reverse lookup in Ashet's keyboard layouts for test script text input.

const std = @import("std");

const maps = std.StaticStringMap([]const u8).initComptime(.{
    .{ "de", @embedFile("layout-de") },
    .{ "pl", @embedFile("layout-pl") },
});

pub const Stroke = struct {
    key: []const u8,
    shift: bool = false,
    altgr: bool = false,
};

pub fn get(name: []const u8) ?[]const u8 {
    return maps.get(name);
}

/// Returns the static name of a supported keymap.
pub fn canonical_name(name: []const u8) ?[]const u8 {
    const index = maps.getIndex(name) orelse return null;
    return maps.keys()[index];
}

pub fn translate(map: []const u8, text: []const u8, allocator: std.mem.Allocator) ![]const Stroke {
    var strokes: std.ArrayList(Stroke) = .empty;
    errdefer strokes.deinit(allocator);

    var rest = text;
    while (rest.len > 0) {
        const match = try find_stroke(map, rest);
        try strokes.append(allocator, match.stroke);
        rest = rest[match.len..];
    }

    return strokes.toOwnedSlice(allocator);
}

fn find_stroke(map: []const u8, text: []const u8) !struct { stroke: Stroke, len: usize } {
    var best: ?Stroke = null;
    var best_len: usize = 0;
    var best_modifiers: usize = 3;

    var lines = std.mem.tokenizeAny(u8, map, "\r\n");
    while (lines.next()) |line| {
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        const directive = tokens.next() orelse continue;
        if (!std.mem.eql(u8, directive, "keymap")) {
            continue;
        }

        const key = tokens.next() orelse continue;
        for (0..4) |level| {
            const value = expand(tokens.next() orelse break);
            if (!std.mem.startsWith(u8, text, value)) {
                continue;
            }

            // Columns encode base, Shift, AltGr, then Shift+AltGr.
            const shift = (level & 1) != 0;
            const altgr = (level & 2) != 0;
            const modifiers = @as(usize, @intFromBool(shift)) + @intFromBool(altgr);

            // Prefer the longest match and then the fewest modifiers.
            if (value.len < best_len or (value.len == best_len and modifiers >= best_modifiers)) {
                continue;
            }

            best = .{ .key = key, .shift = shift, .altgr = altgr };
            best_len = value.len;
            best_modifiers = modifiers;
        }
    }

    return .{ .stroke = best orelse return error.UnrepresentableText, .len = best_len };
}

fn expand(value: []const u8) []const u8 {
    const names = .{
        .LF = "\n",
        .CR = "\r",
        .TAB = "\t",
        .SPACE = " ",
        .NBSPACE = "\u{a0}",
    };

    inline for (@typeInfo(@TypeOf(names)).@"struct".field_names) |name| {
        if (std.mem.eql(u8, value, "<" ++ name ++ ">")) {
            return @field(names, name);
        }
    }

    return value;
}
