//! Launch profiles for the testsuite. Values are parsed as arguments without
//! invoking a shell, and symbol paths are retained for diagnostic tooling.

const std = @import("std");

pub const Config = struct {
    executable: []const u8,
    args: []const Argument,
    symbols: std.StringHashMapUnmanaged([]const u8),

    pub fn argv(
        self: Config,
        allocator: std.mem.Allocator,
        syslog: []const u8,
        qmp: []const u8,
    ) ![][]const u8 {
        const result = try allocator.alloc([]const u8, self.args.len + 1);
        result[0] = self.executable;

        for (self.args, result[1..]) |arg, *slot| {
            slot.* = switch (arg) {
                .literal => |word| word,
                .syslog => syslog,
                .qmp => qmp,
            };
        }

        return result;
    }
};

pub const Argument = union(enum) {
    literal: []const u8,
    syslog,
    qmp,
};

const Section = enum { system, qemu, symbols };

pub const Parser = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    error_line: usize = 1,

    /// The config and its decoded values live in the caller's arena.
    pub fn parse(self: *Parser) !Config {
        var state: ParseState = .{};
        var lines = std.mem.splitScalar(u8, self.source, '\n');
        var line_number: usize = 0;

        while (lines.next()) |raw_line| {
            line_number += 1;
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') {
                continue;
            }

            self.error_line = line_number;
            try state.read_line(self.allocator, line);
        }

        return state.finish();
    }
};

const ParseState = struct {
    section: ?Section = null,
    sections: std.EnumSet(Section) = .{},

    has_driver: bool = false,
    executable: ?[]const u8 = null,
    args: std.ArrayList(Argument) = .empty,
    symbols: std.StringHashMapUnmanaged([]const u8) = .empty,

    has_syslog: bool = false,
    has_qmp: bool = false,

    fn read_line(self: *ParseState, allocator: std.mem.Allocator, line: []const u8) !void {
        if (line[0] == '[') {
            try self.read_section(line);
            return;
        }

        const section = self.section orelse return error.ExpectedSection;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.ExpectedAssignment;
        const key = std.mem.trimEnd(u8, line[0..equals], " \t");
        if (key.len == 0 or std.mem.indexOfAny(u8, key, " \t#\x00") != null) {
            return error.InvalidKey;
        }

        var words: Words = .{ .rest = line[equals + 1 ..] };
        switch (section) {
            .system => try self.read_system(allocator, key, &words),
            .qemu => try self.read_qemu(allocator, key, &words),
            .symbols => {
                const path = try words.single(allocator);
                const entry = try self.symbols.getOrPut(allocator, key);
                if (entry.found_existing) {
                    return error.DuplicateSymbol;
                }
                entry.value_ptr.* = path;
            },
        }
    }

    fn read_section(self: *ParseState, line: []const u8) !void {
        const end = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
        const header = std.mem.trimEnd(u8, line[0..end], " \t");
        if (!std.mem.endsWith(u8, header, "]")) {
            return error.InvalidSection;
        }

        const name = header[1 .. header.len - 1];
        const section = std.meta.stringToEnum(Section, name) orelse return error.UnknownSection;
        if (self.sections.contains(section)) {
            return error.DuplicateSection;
        }

        self.sections.insert(section);
        self.section = section;
    }

    fn read_system(
        self: *ParseState,
        allocator: std.mem.Allocator,
        key: []const u8,
        words: *Words,
    ) !void {
        if (!std.mem.eql(u8, key, "driver")) {
            return error.UnknownSystemKey;
        }
        if (self.has_driver) {
            return error.DuplicateDriver;
        }

        const driver = try words.single(allocator);
        if (!std.mem.eql(u8, driver, "qemu")) {
            return error.UnsupportedDriver;
        }
        self.has_driver = true;
    }

    fn read_qemu(
        self: *ParseState,
        allocator: std.mem.Allocator,
        key: []const u8,
        words: *Words,
    ) !void {
        if (std.mem.eql(u8, key, "exe")) {
            if (self.executable != null) {
                return error.DuplicateExecutable;
            }
            self.executable = try words.single(allocator);
            return;
        }
        if (!std.mem.eql(u8, key, "arg")) {
            return error.UnknownQemuKey;
        }

        const first = try words.next(allocator) orelse return error.ExpectedArgument;
        var word = first;
        while (true) {
            const arg = try self.parse_argument(word);
            try self.args.append(allocator, arg);
            word = try words.next(allocator) orelse break;
        }
    }

    fn parse_argument(self: *ParseState, word: []const u8) !Argument {
        if (std.mem.eql(u8, word, "$SYSLOG")) {
            if (self.has_syslog) {
                return error.DuplicateSyslog;
            }
            self.has_syslog = true;
            return .syslog;
        }
        if (std.mem.eql(u8, word, "$QMP")) {
            if (self.has_qmp) {
                return error.DuplicateQmp;
            }
            self.has_qmp = true;
            return .qmp;
        }

        return .{ .literal = word };
    }

    fn finish(self: ParseState) !Config {
        if (!self.has_driver) {
            return error.MissingDriver;
        }
        const executable = self.executable orelse return error.MissingExecutable;
        if (!self.has_syslog) {
            return error.MissingSyslog;
        }
        if (!self.has_qmp) {
            return error.MissingQmp;
        }

        return .{ .executable = executable, .args = self.args.items, .symbols = self.symbols };
    }
};

const Words = struct {
    rest: []const u8,

    fn single(self: *Words, allocator: std.mem.Allocator) ![]const u8 {
        const word = try self.next(allocator) orelse return error.ExpectedValue;
        const extra = try self.next(allocator);
        if (word.len == 0 or extra != null) {
            return error.ExpectedSingleValue;
        }
        return word;
    }

    fn next(self: *Words, allocator: std.mem.Allocator) !?[]const u8 {
        self.rest = std.mem.trimStart(u8, self.rest, " \t");
        if (self.rest.len == 0 or self.rest[0] == '#') {
            return null;
        }

        var word: std.ArrayList(u8) = .empty;
        errdefer word.deinit(allocator);

        var index: usize = 0;
        var quoted = false;
        while (index < self.rest.len) : (index += 1) {
            const byte = self.rest[index];
            switch (byte) {
                0 => return error.NulInValue,
                '"' => quoted = !quoted,
                ' ', '\t', '#' => {
                    if (!quoted) {
                        break;
                    }
                    try word.append(allocator, byte);
                },
                '\\' => {
                    // Inside quotes, escape a quote or backslash. Elsewhere a
                    // backslash belongs to the argument as written.
                    if (quoted and index + 1 < self.rest.len) {
                        const next_byte = self.rest[index + 1];
                        if (next_byte == '"' or next_byte == '\\') {
                            try word.append(allocator, next_byte);
                            index += 1;
                            continue;
                        }
                    }
                    try word.append(allocator, byte);
                },
                else => try word.append(allocator, byte),
            }
        }

        if (quoted) {
            return error.UnclosedQuote;
        }

        self.rest = self.rest[index..];
        return word.items;
    }
};
