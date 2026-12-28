//! Launch profiles for the testsuite. Values are parsed as arguments without
//! invoking a shell, and symbol paths are retained for diagnostic tooling.

const std = @import("std");

/// Identifies the Ashet OS machine selected by the launch profile.
pub const Target = @import("machine-id").MachineID;

pub const Driver = union(enum) {
    qemu,
    hosted: Hosted,
};

pub const Hosted = struct {
    os: Os,
    size: ?ScreenSize,

    pub const Os = enum { linux, windows, macos };
    pub const LaunchMode = enum { native_linux, native_windows, wine };

    pub fn launch_mode(self: Hosted, host_os: std.Target.Os.Tag) ?LaunchMode {
        return switch (host_os) {
            .linux => switch (self.os) {
                .linux => .native_linux,
                .windows => .wine,
                .macos => null,
            },
            .windows => if (self.os == .windows) .native_windows else null,
            else => null,
        };
    }
};

pub const ScreenSize = struct {
    width: u16,
    height: u16,

    pub fn pixel_count(self: ScreenSize) usize {
        return @as(usize, self.width) * self.height;
    }
};

pub const Config = struct {
    driver: Driver,
    target: Target,
    executable: []const u8,
    args: []const Argument,
    symbols: std.StringHashMapUnmanaged([]const u8),
    has_rpc: bool = false,

    /// Appends the coverage plugin to a QEMU profile.
    pub fn with_coverage(self: Config, allocator: std.mem.Allocator, plugin: []const u8, elf: []const u8, output: []const u8, source_root: []const u8) !Config {
        std.debug.assert(self.driver == .qemu);

        var spec = std.Io.Writer.Allocating.init(allocator);
        defer spec.deinit();
        const keys = [_][]const u8{ "file", "elf", "out", "source_root" };
        const paths = [_][]const u8{ plugin, elf, output, source_root };
        for (keys, paths, 0..) |key, path, index| {
            if (index != 0) {
                try spec.writer.writeByte(',');
            }
            try spec.writer.print("{s}=", .{key});

            // QEMU treats a doubled comma as part of the option value.
            var parts = std.mem.splitScalar(u8, path, ',');
            try spec.writer.writeAll(parts.first());
            while (parts.next()) |part| {
                try spec.writer.writeAll(",,");
                try spec.writer.writeAll(part);
            }
        }

        const args = try allocator.alloc(Argument, self.args.len + 2);
        errdefer allocator.free(args);
        @memcpy(args[0..self.args.len], self.args);
        args[self.args.len..][0..2].* = .{ .{ .literal = "-plugin" }, .{ .literal = try spec.toOwnedSlice() } };

        var result = self;
        result.args = args;
        return result;
    }

    /// Builds the QEMU command line in the caller's arena using the selected socket paths.
    pub fn argv(
        self: Config,
        allocator: std.mem.Allocator,
        syslog: []const u8,
        qmp: []const u8,
        rpc: ?[]const u8,
    ) ![][]const u8 {
        const result = try allocator.alloc([]const u8, self.args.len + 1);
        result[0] = self.executable;

        for (self.args, result[1..]) |arg, *slot| {
            slot.* = switch (arg) {
                .literal => |word| word,
                .syslog => try std.fmt.allocPrint(allocator, "unix:{s},server=off", .{syslog}),
                .qmp => try std.fmt.allocPrint(allocator, "unix:{s},server=off", .{qmp}),
                .rpc => if (rpc) |path|
                    try std.fmt.allocPrint(allocator, "unix:{s},server=off", .{path})
                else
                    "null",
                .rpc_chardev => |id| if (rpc) |path|
                    try std.fmt.allocPrint(allocator, "socket,id={s},path={s},server=off", .{ id, path })
                else
                    try std.fmt.allocPrint(allocator, "null,id={s}", .{id}),
            };
        }

        return result;
    }

    /// Builds hosted launch arguments with plain logs and adds COM1 and COM2 for an RPC run.
    pub fn hosted_argv(self: Config, allocator: std.mem.Allocator, mode: Hosted.LaunchMode, input_endpoint: std.Io.net.IpAddress, video_endpoint: std.Io.net.IpAddress, serial_port: ?u16) ![][]const u8 {
        const wine = mode == .wine;
        const prefix_len: usize = if (wine) 1 else 0;
        const profile_args_start = prefix_len + 2;
        const device_start = profile_args_start + self.args.len;
        const result = try allocator.alloc([]const u8, device_start + @as(usize, if (serial_port != null) 4 else 2));
        errdefer allocator.free(result);

        if (wine) result[0] = "wine";
        result[prefix_len] = self.executable;
        result[prefix_len + 1] = "--no-color";
        for (self.args, result[profile_args_start..device_start]) |arg, *slot| {
            slot.* = arg.literal;
            if (serial_port != null and (std.mem.startsWith(u8, arg.literal, "serial;") or std.mem.eql(u8, arg.literal, "serial")))
                return error.ConflictingHostedSerialDevice;
        }
        const size = self.driver.hosted.size.?;
        const input = try std.fmt.allocPrint(allocator, "input;tcp;{f}", .{Tcp_Endpoint{ .address = input_endpoint }});
        errdefer allocator.free(input);
        const video = try std.fmt.allocPrint(allocator, "video;tcp;{d};{d};{f}", .{
            size.width, size.height, Tcp_Endpoint{ .address = video_endpoint },
        });
        errdefer allocator.free(video);
        result[device_start..][0..2].* = .{ input, video };
        if (serial_port) |port| {
            result[device_start + 2] = "serial;dummy";
            result[device_start + 3] = try std.fmt.allocPrint(allocator, "serial;tcp;127.0.0.1;{d}", .{port});
        }
        return result;
    }
};

const Tcp_Endpoint = struct {
    address: std.Io.net.IpAddress,

    /// Formats a numeric address and port as separate hosted arguments.
    pub fn format(endpoint: Tcp_Endpoint, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (endpoint.address) {
            .ip4 => |ip| try writer.print("{d}.{d}.{d}.{d};{d}", .{ ip.bytes[0], ip.bytes[1], ip.bytes[2], ip.bytes[3], ip.port }),
            .ip6 => |ip| try writer.print("{f};{d}", .{ std.Io.net.Ip6Address.Unresolved{ .bytes = ip.bytes, .interface_name = null }, ip.port }),
        }
    }
};

pub const Argument = union(enum) {
    literal: []const u8,
    syslog,
    qmp,
    rpc,
    rpc_chardev: []const u8,
};

const Section = enum { system, qemu, hosted, symbols };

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

    driver: ?std.meta.Tag(Driver) = null,
    target: ?Target = null,
    executable: ?[]const u8 = null,
    args: std.ArrayList(Argument) = .empty,
    symbols: std.StringHashMapUnmanaged([]const u8) = .empty,
    hosted_os: ?Hosted.Os = null,
    screen_size: ?ScreenSize = null,

    has_syslog: bool = false,
    has_qmp: bool = false,
    has_rpc: bool = false,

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
            .qemu, .hosted => try self.read_backend(section, allocator, key, &words),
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
        if ((section == .qemu and self.sections.contains(.hosted)) or
            (section == .hosted and self.sections.contains(.qemu)))
        {
            return error.ConflictingBackendSections;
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
        if (std.mem.eql(u8, key, "driver")) {
            if (self.driver != null) {
                return error.DuplicateDriver;
            }
            const driver = try words.single(allocator);
            self.driver = std.meta.stringToEnum(std.meta.Tag(Driver), driver) orelse return error.UnsupportedDriver;
        } else if (std.mem.eql(u8, key, "target")) {
            if (self.target != null) {
                return error.DuplicateTarget;
            }
            const target = try words.single(allocator);
            self.target = std.meta.stringToEnum(Target, target) orelse return error.InvalidTarget;
        } else {
            return error.UnknownSystemKey;
        }
    }

    fn read_backend(
        self: *ParseState,
        section: Section,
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

        if (section == .hosted and std.mem.eql(u8, key, "os")) {
            if (self.hosted_os != null) {
                return error.DuplicateHostedOs;
            }

            const value = try words.single(allocator);
            self.hosted_os = std.meta.stringToEnum(Hosted.Os, value) orelse return error.InvalidHostedOs;
            return;
        }

        if (section == .hosted and std.mem.eql(u8, key, "size")) {
            if (self.screen_size != null) {
                return error.DuplicateScreenSize;
            }

            const value = try words.single(allocator);
            self.screen_size = try parse_screen_size(value);
            return;
        }

        if (!std.mem.eql(u8, key, "arg")) {
            return if (section == .qemu) error.UnknownQemuKey else error.UnknownHostedKey;
        }

        var word = try words.next(allocator) orelse return error.ExpectedArgument;
        while (true) {
            const arg = try self.parse_argument(section, word);
            try self.args.append(allocator, arg);
            word = try words.next(allocator) orelse break;
        }
    }

    fn parse_argument(self: *ParseState, section: Section, word: []const u8) !Argument {
        if (std.mem.eql(u8, word, "$SYSLOG")) {
            if (section != .qemu) {
                return error.UnexpectedSyslog;
            }
            if (self.has_syslog) {
                return error.DuplicateSyslog;
            }
            self.has_syslog = true;
            return .syslog;
        }
        if (std.mem.eql(u8, word, "$QMP")) {
            if (section != .qemu) {
                return error.UnexpectedQmp;
            }
            if (self.has_qmp) {
                return error.DuplicateQmp;
            }
            self.has_qmp = true;
            return .qmp;
        }
        const chardev_prefix = "$RPC,id=";
        const chardev_id = if (std.mem.startsWith(u8, word, chardev_prefix)) word[chardev_prefix.len..] else null;
        if (std.mem.eql(u8, word, "$RPC") or chardev_id != null) {
            if (section != .qemu)
                return error.UnexpectedRpc;
            if (self.has_rpc)
                return error.DuplicateRpc;

            self.has_rpc = true;
            if (chardev_id) |id| {
                if (id.len == 0 or std.mem.indexOfScalar(u8, id, ',') != null)
                    return error.InvalidRpcChardevId;
                return .{ .rpc_chardev = id };
            }
            return .rpc;
        }

        return .{ .literal = word };
    }

    fn finish(self: ParseState) !Config {
        const driver = self.driver orelse return error.MissingDriver;
        const target = self.target orelse return error.MissingTarget;
        const expected_section: Section = switch (driver) {
            .qemu => .qemu,
            .hosted => .hosted,
        };
        if (!self.sections.contains(expected_section)) {
            return error.MissingBackendSection;
        }

        const executable = self.executable orelse return error.MissingExecutable;
        const backend: Driver = switch (driver) {
            .qemu => blk: {
                if (!self.has_syslog) {
                    return error.MissingSyslog;
                }
                if (!self.has_qmp) {
                    return error.MissingQmp;
                }
                break :blk .qemu;
            },
            .hosted => blk: {
                const os = self.hosted_os orelse .linux;
                if (os != .macos and self.screen_size == null) {
                    return error.MissingScreenSize;
                }
                break :blk .{ .hosted = .{ .os = os, .size = self.screen_size } };
            },
        };

        return .{
            .driver = backend,
            .target = target,
            .executable = executable,
            .args = self.args.items,
            .symbols = self.symbols,
            .has_rpc = self.has_rpc,
        };
    }
};

fn parse_screen_size(value: []const u8) !ScreenSize {
    const split = std.mem.indexOfScalar(u8, value, 'x') orelse return error.InvalidScreenSize;
    const width_text = value[0..split];
    const height_text = value[split + 1 ..];
    for ([_][]const u8{ width_text, height_text }) |component| {
        for (component) |byte| {
            if (!std.ascii.isDigit(byte)) {
                return error.InvalidScreenSize;
            }
        }
    }
    const width = std.fmt.parseInt(u16, width_text, 10) catch return error.InvalidScreenSize;
    const height = std.fmt.parseInt(u16, height_text, 10) catch return error.InvalidScreenSize;
    const size: ScreenSize = .{ .width = width, .height = height };
    const max_dimension: u16 = @as(u16, std.math.maxInt(i16)) + 1;
    if (width == 0 or height == 0 or width > max_dimension or height > max_dimension or size.pixel_count() > 64 * 1024 * 1024) {
        return error.InvalidScreenSize;
    }
    return size;
}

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
