//! Executes parsed scripts against a backend that supplies the clock, console
//! log, and input and capture operations.

const std = @import("std");
const abi = @import("ashet-abi");
const dsl = @import("dsl.zig");
const duration = @import("duration.zig");
const keymaps = @import("keymaps");
const image = @import("image.zig");
const lua = @import("lua.zig");

const Allocator = std.mem.Allocator;

const ready_marker = "main: start application successfully loaded!";
const panic_marker = "panic:";
const poll_ms = 20;
const mouse_interval_ms = 16;

pub const Timeouts = struct {
    boot: duration.Duration = .from_milliseconds(60_000),
    console_wait: duration.Duration = .from_milliseconds(10_000),
    script: duration.Duration = .from_milliseconds(120_000),
};

pub fn Runner(comptime Backend: type) type {
    return struct {
        backend: *Backend,
        allocator: Allocator,
        output: image.Output,
        timeouts: Timeouts,
        script_dir: []const u8 = ".",
        lua_vm: lua.VM = .{},

        // Set when an error needs to be attributed to a statement or pattern.
        statement: ?*const dsl.Statement = null,
        console_pattern: ?[]const u8 = null,

        keymap: []const u8 = "de",

        // Waits consume matches. Assertions always search from the last barrier.
        wait_cursor: u64 = 0,
        assertion_cursor: u64 = 0,

        next_health: i64 = std.math.minInt(i64),
        panic_match: Matcher = .{
            .needle = panic_marker,
            .prefix = &panic_prefix,
            .ignore_ascii_case = true,
        },

        const Self = @This();

        const panic_prefix = blk: {
            var values: [panic_marker.len]usize = undefined;
            make_prefix(panic_marker, &values);
            break :blk values;
        };

        pub fn run(self: *Self, statements: []const dsl.Statement, boot_deadline: i64) !void {
            _ = try self.wait_for_console(ready_marker, 0, boot_deadline, error.BootTimeout);

            // Setup and startup have their own deadline. Script time starts here.
            const deadline = self.backend.now() +| self.timeouts.script.milliseconds();
            try self.execute(statements, deadline);
            try self.pulse(deadline, error.ScriptTimeout);
        }

        pub fn check_console(self: *Self) !void {
            const panic_end = try self.panic_match.scan(self.backend);
            if (panic_end != null) {
                return error.KernelPanic;
            }
        }

        fn execute(self: *Self, statements: []const dsl.Statement, deadline: i64) anyerror!void {
            for (statements) |*statement| {
                self.statement = statement;
                self.console_pattern = null;

                try self.pulse(deadline, error.ScriptTimeout);
                try self.execute_action(statement.action, deadline);
            }
        }

        fn execute_action(self: *Self, action: dsl.Action, deadline: i64) !void {
            switch (action) {
                .delay => |delay| try self.delay_until(self.backend.now() +| delay.milliseconds(), deadline),
                .wait_console => |needle| try self.wait_from_cursor(needle, deadline),
                .assert_console => |needle| try self.assert_console(needle),
                .barrier => self.assertion_cursor = try self.backend.console_size(),

                .repeat => |repeat| {
                    if (repeat.body.len == 0) {
                        return;
                    }

                    for (0..repeat.count) |_| {
                        try self.execute(repeat.body, deadline);
                    }
                },

                .move => |movement| try self.move(movement.delta, movement.duration.milliseconds(), deadline),
                .button => |button| try self.backend.button(button.button, button.down, deadline),
                .scroll => |delta| try self.scroll(delta, deadline),
                .keymap => |name| {
                    if (keymaps.get(name) == null) {
                        return error.UnknownKeymap;
                    }

                    self.keymap = name;
                },
                .type_text => |inputs| try self.type_inputs(inputs, deadline),
                .lua_load, .lua_call => try self.lua_vm.execute(self.output.io, self.allocator, self.script_dir, action, deadline),

                .screenshot => |path| {
                    const capture = try self.backend.capture(self.allocator, deadline);
                    defer capture.deinit(self.allocator);

                    try self.output.write(path, capture.frame);
                },
            }
        }

        fn wait_from_cursor(self: *Self, needle: []const u8, script_deadline: i64) !void {
            const wait_deadline = self.backend.now() +| self.timeouts.console_wait.milliseconds();
            const timeout = if (script_deadline <= wait_deadline)
                error.ScriptTimeout
            else
                error.ConsoleTimeout;

            self.wait_cursor = try self.wait_for_console(
                needle,
                self.wait_cursor,
                @min(script_deadline, wait_deadline),
                timeout,
            );
        }

        fn assert_console(self: *Self, needle: []const u8) !void {
            self.console_pattern = needle;

            const prefix = try self.allocator.alloc(usize, needle.len);
            defer self.allocator.free(prefix);
            make_prefix(needle, prefix);

            var matcher: Matcher = .{
                .needle = needle,
                .prefix = prefix,
                .cursor = self.assertion_cursor,
            };
            const match_end = try matcher.scan(self.backend);
            if (match_end == null) {
                return error.ConsoleAssertionFailed;
            }
        }

        // Check the log at every poll. Backends can space out health checks
        // when they require a command exchange.
        fn pulse(self: *Self, deadline: i64, timeout: anyerror) !void {
            if (self.backend.now() >= deadline) {
                return timeout;
            }

            try self.check_console();

            if (self.backend.now() >= self.next_health) {
                try self.backend.check(deadline);
                self.next_health = self.backend.now() +| Backend.health_interval_ms;
            }
        }

        fn wait_for_console(
            self: *Self,
            needle: []const u8,
            start: u64,
            deadline: i64,
            timeout: anyerror,
        ) !u64 {
            self.console_pattern = needle;

            const prefix = try self.allocator.alloc(usize, needle.len);
            defer self.allocator.free(prefix);
            make_prefix(needle, prefix);

            var matcher: Matcher = .{ .needle = needle, .prefix = prefix, .cursor = start };
            while (true) {
                try self.pulse(deadline, timeout);

                const match_end = try matcher.scan(self.backend);
                if (match_end) |end| {
                    return end;
                }

                const remaining = deadline - self.backend.now();
                if (remaining <= 0) {
                    return timeout;
                }

                try self.backend.sleep(@min(poll_ms, remaining));
            }
        }

        fn delay_until(self: *Self, end: i64, deadline: i64) !void {
            while (true) {
                try self.pulse(deadline, error.ScriptTimeout);

                const now = self.backend.now();
                if (now >= end) {
                    return;
                }

                const remaining = @min(end, deadline) - now;
                try self.backend.sleep(@min(poll_ms, @max(1, remaining)));
            }
        }

        fn move(self: *Self, delta: dsl.Delta, ms: i64, deadline: i64) !void {
            const start = self.backend.now();
            var previous: dsl.Delta = .{ .x = 0, .y = 0 };
            var elapsed: i64 = 0;

            while (true) {
                elapsed = @min(ms, elapsed +| mouse_interval_ms);
                try self.delay_until(start +| elapsed, deadline);

                // Interpolate the total distance so that rounding individual
                // steps cannot change the final displacement.
                const current: dsl.Delta = if (ms == 0)
                    delta
                else
                    .{
                        .x = @intCast(@divTrunc(@as(i128, delta.x) * elapsed, ms)),
                        .y = @intCast(@divTrunc(@as(i128, delta.y) * elapsed, ms)),
                    };

                const x = @as(i64, current.x) - previous.x;
                const y = @as(i64, current.y) - previous.y;
                try self.send_motion(x, y, deadline);

                if (elapsed == ms) {
                    return;
                }

                previous = current;
            }
        }

        // The BIOS target's PS/2 mouse needs large steps split into packets.
        fn send_motion(self: *Self, x: i64, y: i64, deadline: i64) !void {
            var remaining_x = x;
            var remaining_y = y;

            while (remaining_x != 0 or remaining_y != 0) {
                const dx: i32 = @intCast(std.math.clamp(remaining_x, -127, 127));
                const dy: i32 = @intCast(std.math.clamp(remaining_y, -127, 127));

                try self.pulse(deadline, error.ScriptTimeout);
                try self.backend.motion(.{ .x = dx, .y = dy }, deadline);

                remaining_x -= dx;
                remaining_y -= dy;
            }
        }

        fn scroll(self: *Self, delta: dsl.Delta, deadline: i64) !void {
            var remaining = delta;

            while (remaining.x != 0 or remaining.y != 0) {
                const x = std.math.clamp(remaining.x, -1, 1);
                const y = std.math.clamp(remaining.y, -1, 1);

                try self.pulse(deadline, error.ScriptTimeout);
                try self.backend.wheel(.{ .x = x, .y = y }, deadline);

                remaining.x -= x;
                remaining.y -= y;
                if (remaining.x != 0 or remaining.y != 0) {
                    try self.delay_until(self.backend.now() +| mouse_interval_ms, deadline);
                }
            }
        }

        fn type_inputs(self: *Self, inputs: []const dsl.TypeInput, deadline: i64) !void {
            const map = keymaps.get(self.keymap).?;
            var strokes: std.ArrayList(KeyStroke) = .empty;
            defer strokes.deinit(self.allocator);

            for (inputs) |input| {
                switch (input) {
                    .text => |text| {
                        const translated = try keymaps.translate(map, text, self.allocator);
                        defer self.allocator.free(translated);
                        for (translated) |stroke| {
                            try strokes.append(self.allocator, .{
                                .key = try resolve_key(stroke.key),
                                .shift = stroke.shift,
                                .altgr = stroke.altgr,
                            });
                        }
                    },
                    .key => |name| {
                        const usage = try resolve_key(name);
                        try strokes.append(self.allocator, .{ .key = usage });
                    },
                }
            }

            // Validate the entire sequence before sending any key events.
            for (strokes.items) |stroke| {
                try self.backend.validate_key(stroke.key);
                if (stroke.shift) {
                    try self.backend.validate_key(.left_shift);
                }
                if (stroke.altgr) {
                    try self.backend.validate_key(.right_alt);
                }
            }

            for (strokes.items) |stroke| {
                try self.tap(stroke, deadline);
            }
        }

        fn tap(self: *Self, stroke: KeyStroke, deadline: i64) !void {
            if (stroke.shift) {
                try self.key(.left_shift, true, deadline);
            }
            if (stroke.altgr) {
                try self.key(.right_alt, true, deadline);
            }

            try self.key(stroke.key, true, deadline);
            try self.key(stroke.key, false, deadline);

            if (stroke.altgr) {
                try self.key(.right_alt, false, deadline);
            }
            if (stroke.shift) {
                try self.key(.left_shift, false, deadline);
            }
        }

        fn key(self: *Self, usage: abi.KeyUsageCode, down: bool, deadline: i64) !void {
            try self.pulse(deadline, error.ScriptTimeout);
            try self.backend.key(usage, down, deadline);
            try self.delay_until(self.backend.now() +| 10, deadline);
        }
    };
}

const Matcher = struct {
    needle: []const u8,
    prefix: []const usize,
    // Case-insensitive matchers use a lowercase needle and prefix table.
    ignore_ascii_case: bool = false,

    // Retain a partial match across short reads and subsequent scans.
    cursor: u64 = 0,
    matched: usize = 0,

    /// Search only the serial bytes visible when this scan starts.
    fn scan(self: *Matcher, backend: anytype) !?u64 {
        const end = try backend.console_size();
        var buffer: [4096]u8 = undefined;

        while (self.cursor < end) {
            const len: usize = @min(buffer.len, end - self.cursor);
            const got = try backend.read_console(self.cursor, buffer[0..len]);

            if (got == 0) {
                return error.ConsoleLogChanged;
            }

            for (buffer[0..got]) |byte| {
                self.cursor += 1;
                const match_byte = if (self.ignore_ascii_case)
                    std.ascii.toLower(byte)
                else
                    byte;
                self.matched = next_match_length(self.needle, self.prefix, self.matched, match_byte);

                if (self.matched == self.needle.len) {
                    self.matched = self.prefix[self.matched - 1];
                    return self.cursor;
                }
            }
        }

        return null;
    }
};

const KeyStroke = struct {
    key: abi.KeyUsageCode,
    shift: bool = false,
    altgr: bool = false,
};

fn resolve_key(name: []const u8) !abi.KeyUsageCode {
    for (std.enums.values(abi.KeyUsageCode)) |usage| {
        if (std.ascii.eqlIgnoreCase(name, @tagName(usage))) {
            return usage;
        }
    }

    return error.UnsupportedKey;
}

fn make_prefix(needle: []const u8, prefix: []usize) void {
    prefix[0] = 0;
    var matched: usize = 0;

    for (needle[1..], 1..) |byte, i| {
        matched = next_match_length(needle, prefix[0..i], matched, byte);
        prefix[i] = matched;
    }
}

// Knuth–Morris–Pratt fallback. On mismatch, reuse the longest prefix that is
// already present at the end of the matched bytes.
fn next_match_length(needle: []const u8, prefix: []const usize, previous: usize, byte: u8) usize {
    var matched = previous;

    while (matched != 0 and byte != needle[matched]) {
        matched = prefix[matched - 1];
    }

    if (byte == needle[matched]) {
        return matched + 1;
    }

    return matched;
}
