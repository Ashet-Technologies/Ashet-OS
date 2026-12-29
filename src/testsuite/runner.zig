//! Provides test operations backed by the guest clock, console, input, and video.

const std = @import("std");
const abi = @import("ashet-abi");
const input = @import("input.zig");
const duration = @import("duration.zig");
const keymaps = @import("keymaps");
const image = @import("image.zig");

const Allocator = std.mem.Allocator;

/// Console message indicating that the boot application has started.
pub const ready_marker = "main: start application successfully loaded!";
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
        keymap: []const u8 = "de",

        // Waits consume matches. Assertions always search from the last barrier.
        wait_cursor: u64 = 0,
        assertion_cursor: u64 = 0,

        next_health: i64 = std.math.minInt(i64),
        panicked: bool = false,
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

        /// Waits for the boot application's readiness message.
        pub fn wait_for_boot(self: *Self, deadline: i64) !void {
            _ = try self.wait_for_console(ready_marker, 0, deadline, error.BootTimeout);
        }

        /// Returns the backend's monotonic clock in milliseconds.
        pub fn now(self: *Self) i64 {
            return self.backend.now();
        }

        /// Checks the deadline and guest state before running a script operation.
        pub fn check_script(self: *Self, deadline: i64) !void {
            try self.pulse(deadline, error.ScriptTimeout);
        }

        /// Reports a panic even if a Lua protected call caught the original error.
        pub fn check_console(self: *Self) !void {
            if (!self.panicked) {
                self.panicked = (try self.panic_match.scan(self.backend)) != null;
            }
            if (self.panicked)
                return error.KernelPanic;
        }

        /// Waits for the given duration while continuing to monitor the guest.
        pub fn delay(self: *Self, milliseconds: u32, deadline: i64) !void {
            try self.delay_until(self.now() +| milliseconds, deadline);
        }

        /// Waits for a nonempty console substring and consumes the match.
        pub fn wait_from_cursor(self: *Self, needle: []const u8, script_deadline: i64) !void {
            if (needle.len == 0)
                return error.EmptyConsolePattern;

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

        /// Checks the console output visible since the last barrier.
        pub fn assert_console(self: *Self, needle: []const u8) !void {
            if (needle.len == 0)
                return error.EmptyConsolePattern;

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

        /// Advances the console assertion cursor past the currently visible output.
        pub fn barrier(self: *Self) !void {
            self.assertion_cursor = try self.backend.console_size();
        }

        /// Selects the keyboard layout used to translate text input.
        pub fn set_keymap(self: *Self, name: []const u8) !void {
            self.keymap = keymaps.canonical_name(name) orelse return error.UnknownKeymap;
        }

        /// Changes the state of a mouse button.
        pub fn button(self: *Self, name: input.Button, down: bool, deadline: i64) !void {
            try self.backend.button(name, down, deadline);
        }

        /// Saves a guest frame to a relative path in the run's artifact directory.
        pub fn capture_screen(self: *Self, path: []const u8, deadline: i64) !void {
            try image.validate_path(path);
            const format = try image.Format.from_path(path);
            const capture = try self.backend.capture(self.allocator, deadline);
            defer capture.deinit(self.allocator);

            try self.output.write(path, format, capture.frame);
        }

        /// Checks a single current frame for the complete reference image.
        pub fn assert_screen_contains(self: *Self, script_dir: []const u8, path: []const u8, deadline: i64) !void {
            const reference = try image.read_reference(self.allocator, self.output.io, script_dir, path);
            defer reference.deinit(self.allocator);
            const capture = try self.backend.capture(self.allocator, deadline);
            defer capture.deinit(self.allocator);

            if (!capture.frame.contains(reference.frame))
                return error.ScreenAssertionFailed;
        }

        fn delay_until(self: *Self, end: i64, deadline: i64) !void {
            while (true) {
                try self.pulse(deadline, error.ScriptTimeout);

                const current_time = self.backend.now();
                if (current_time >= end) {
                    return;
                }

                const remaining = @min(end, deadline) - current_time;
                try self.backend.sleep(@min(poll_ms, @max(1, remaining)));
            }
        }

        /// Moves the guest pointer by the requested relative distance over time.
        pub fn move(self: *Self, delta: input.Delta, ms: u32, deadline: i64) !void {
            const start = self.backend.now();
            var previous: input.Delta = .{ .x = 0, .y = 0 };
            var elapsed: i64 = 0;

            while (true) {
                elapsed = @min(ms, elapsed +| mouse_interval_ms);
                try self.delay_until(start +| elapsed, deadline);

                // Interpolate the total distance so that rounding individual
                // steps cannot change the final displacement.
                const current: input.Delta = if (ms == 0)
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

        /// Sends horizontal and vertical wheel steps to the guest.
        pub fn scroll(self: *Self, delta: input.Delta, deadline: i64) !void {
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

        /// Translates and validates the complete input sequence before sending any key events.
        pub fn type_inputs(self: *Self, inputs: []const input.Type_Input, deadline: i64) !void {
            const map = keymaps.get(self.keymap).?;
            var strokes: std.ArrayList(KeyStroke) = .empty;
            defer strokes.deinit(self.allocator);

            for (inputs) |item| {
                switch (item) {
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
                    .key => |usage| try strokes.append(self.allocator, .{ .key = usage }),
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
