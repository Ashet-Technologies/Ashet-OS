const std = @import("std");
const config = @import("config.zig");
const dsl = @import("dsl.zig");
const Duration = @import("duration.zig").Duration;
const runner = @import("runner.zig");
const maps = @import("keymaps");
const image = @import("image.zig");

const testing = std.testing;

test "durations parse seconds and milliseconds within the u32 range" {
    try testing.expectEqual(Duration.zero, try Duration.parse("0ms"));
    try testing.expectEqual(Duration.from_milliseconds(250), try Duration.parse("250ms"));
    try testing.expectEqual(Duration.from_milliseconds(5000), try Duration.parse("5s"));
    try testing.expectEqual(
        Duration.from_milliseconds(std.math.maxInt(u32)),
        try Duration.parse("4294967295ms"),
    );

    const invalid = [_][]const u8{
        "",
        "5",
        "ms",
        "-1s",
        "1_000ms",
        "4294967296ms",
        "4294968s",
    };
    for (invalid) |text| {
        try testing.expectError(error.InvalidDuration, Duration.parse(text));
    }
}

test "QEMU profile preserves argument order and symbol paths" {
    const source =
        \\# BIOS profile
        \\[system]
        \\driver=qemu # backend
        \\[qemu] # arguments
        \\exe="./tools/my qemu"
        \\arg=-serial $SYSLOG
        \\arg=-drive "file=images/my #disk.img",format=raw # boot image
        \\arg=-append "one\"two\\three"
        \\arg=-qmp $QMP
        \\[symbols]
        \\init.ashex="debug/init # test.elf"
        \\kernel=debug/kernel.elf # only metadata
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var parser: config.Parser = .{ .allocator = allocator, .source = source };
    const profile = try parser.parse();
    const args = try profile.argv(allocator, "unix:/syslog,server=off", "unix:/qmp,server=off");

    const expected = [_][]const u8{
        "./tools/my qemu",
        "-serial",
        "unix:/syslog,server=off",
        "-drive",
        "file=images/my #disk.img,format=raw",
        "-append",
        "one\"two\\three",
        "-qmp",
        "unix:/qmp,server=off",
    };
    try testing.expectEqual(expected.len, args.len);
    for (expected, args) |argument, actual| {
        try testing.expectEqualStrings(argument, actual);
    }

    try testing.expectEqual(2, profile.symbols.count());
    try testing.expectEqualStrings("debug/init # test.elf", profile.symbols.get("init.ashex").?);
    try testing.expectEqualStrings("debug/kernel.elf", profile.symbols.get("kernel").?);
}

test "QEMU profile requires one of each socket placeholder and rejects malformed arguments" {
    const base = "[system]\ndriver=qemu\n[qemu]\nexe=qemu\n";
    const cases = [_]struct { source: []const u8, err: anyerror, line: usize }{
        .{ .source = base ++ "arg=-qmp $QMP\n", .err = error.MissingSyslog, .line = 5 },
        .{ .source = base ++ "arg=-serial $SYSLOG\n", .err = error.MissingQmp, .line = 5 },
        .{ .source = base ++ "arg=$SYSLOG\narg=$SYSLOG\n", .err = error.DuplicateSyslog, .line = 6 },
        .{ .source = base ++ "arg=$QMP $QMP\n", .err = error.DuplicateQmp, .line = 5 },
        .{ .source = base ++ "arg=\"disk path\n", .err = error.UnclosedQuote, .line = 5 },
        .{ .source = base ++ "arg= # no arguments\n", .err = error.ExpectedArgument, .line = 5 },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for (cases) |case| {
        var parser: config.Parser = .{ .allocator = arena.allocator(), .source = case.source };

        try testing.expectError(case.err, parser.parse());
        try testing.expectEqual(case.line, parser.error_line);
    }
}

test "DSL parses nested loops, aliases, strings, and both scroll forms" {
    const source =
        \\wait 5s # idle
        \\repeat 2 {
        \\  repeat 1 { mouse lmb up }
        \\  mouse move 10 -50 250ms
        \\}
        \\mouse scroll 50
        \\mouse scroll 50 25
        \\type "Hello, \"World\" #1" Return
        \\screenshot "nested/my photo.abm"
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var parser: dsl.Parser = .{ .allocator = arena.allocator(), .source = source };
    const script = try parser.parse();

    try testing.expectEqual(6, script.len);
    try testing.expectEqual(Duration.from_milliseconds(5000), script[0].action.delay);

    const outer = script[1].action.repeat.body;
    const inner = outer[0].action.repeat.body;
    try testing.expectEqual(.left, inner[0].action.button.button);
    try testing.expectEqual(-50, outer[1].action.move.delta.y);
    try testing.expectEqual(Duration.from_milliseconds(250), outer[1].action.move.duration);

    try testing.expectEqual(dsl.Delta{ .x = 0, .y = 50 }, script[2].action.scroll);
    try testing.expectEqual(dsl.Delta{ .x = 50, .y = 25 }, script[3].action.scroll);

    const inputs = script[4].action.type_text;
    try testing.expectEqual(2, inputs.len);
    try testing.expectEqualStrings("Hello, \"World\" #1", inputs[0].text);
    try testing.expectEqualStrings("Return", inputs[1].key);
    try testing.expectEqualStrings("nested/my photo.abm", script[5].action.screenshot);
}

test "syntax errors identify the script location" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var parser: dsl.Parser = .{ .allocator = arena.allocator(), .source = "wait 5s\nscreenshot ../outside.abm\n" };
    try testing.expectError(error.InvalidScreenshotPath, parser.parse());
    try testing.expectEqual(dsl.Location{ .line = 2, .column = 12 }, parser.error_location);
}

test "DSL rejects extra arguments at the first unexpected token" {
    const cases = [_]struct { source: []const u8, column: usize }{
        .{ .source = "wait 10s \"foo\"\n", .column = 10 },
        .{ .source = "wait \"ready\" extra", .column = 14 },
        .{ .source = "barrier extra # comment\n", .column = 9 },
        .{ .source = "screenshot foo.abm extra\n", .column = 20 },
        .{ .source = "mouse scroll 1 2 3\n", .column = 18 },
        .{ .source = "repeat 1 { wait 10s \"foo\" }", .column = 21 },
        .{ .source = "repeat 1 { barrier } extra", .column = 22 },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for (cases) |case| {
        var parser: dsl.Parser = .{ .allocator = arena.allocator(), .source = case.source };

        try testing.expectError(error.ExpectedEndOfStatement, parser.parse());
        try testing.expectEqual(dsl.Location{ .line = 1, .column = case.column }, parser.error_location);
    }
}

// Model time and serial output without starting QEMU.
const Fake = struct {
    const KeyEvent = struct {
        name: []const u8,
        down: bool,
    };

    ms: i64 = 0,
    console: []const u8 = "boot\nclassic desktop ready!\ntick",
    later: []const u8 = "\ntick\nfresh",
    later_ms: i64 = 20,

    delta: dsl.Delta = .{ .x = 0, .y = 0 },
    wheel_delta: dsl.Delta = .{ .x = 0, .y = 0 },
    transitions: usize = 0,
    key_changes: usize = 0,
    key_events: [64]KeyEvent = undefined,

    pub fn now(self: *Fake) i64 {
        return self.ms;
    }

    pub fn sleep(self: *Fake, ms: i64) !void {
        self.ms += ms;
    }

    pub fn console_size(self: *Fake) !u64 {
        const later_len = if (self.ms >= self.later_ms)
            self.later.len
        else
            0;
        return self.console.len + later_len;
    }

    pub fn read_console(self: *Fake, offset: u64, buffer: []u8) !usize {
        const pos: usize = @intCast(offset);
        const data = if (pos < self.console.len)
            self.console[pos..]
        else
            self.later[pos - self.console.len ..];

        // Force matches to span reads in the runner tests.
        const len = @min(2, buffer.len, data.len);
        @memcpy(buffer[0..len], data[0..len]);
        return len;
    }

    pub fn check(_: *Fake, _: i64) !void {}

    pub fn motion(self: *Fake, delta: dsl.Delta, _: i64) !void {
        try testing.expect(@abs(delta.x) <= 127 and @abs(delta.y) <= 127);
        self.delta.x += delta.x;
        self.delta.y += delta.y;
    }

    pub fn wheel(self: *Fake, delta: dsl.Delta, _: i64) !void {
        self.wheel_delta.x += delta.x;
        self.wheel_delta.y += delta.y;
    }

    pub fn button(self: *Fake, _: dsl.Button, _: bool, _: i64) !void {
        self.transitions += 1;
    }

    pub fn validate_key(_: *Fake, _: []const u8) !void {}

    pub fn key(self: *Fake, name: []const u8, down: bool, _: i64) !void {
        self.key_events[self.key_changes] = .{ .name = name, .down = down };
        self.key_changes += 1;
    }

    pub fn capture(_: *Fake, allocator: std.mem.Allocator, _: i64) !image.Capture {
        const bytes = try allocator.dupe(u8, &.{ 0xff, 0xff, 0xff });
        return .{ .rgb = .{ .width = 1, .height = 1, .pixels = bytes }, .storage = bytes };
    }
};

test "boot, actions, and independent console cursors work across short reads" {
    const source =
        \\wait "ready!"
        \\wait "tick"
        \\assert console "classic desktop"
        \\barrier
        \\wait "tick"
        \\assert console "fresh"
        \\repeat 2 {
        \\  mouse move 150 -31 32ms
        \\  mouse left down
        \\  mouse lmb up
        \\}
        \\mouse scroll -2 1
        \\type "H" Return
        \\screenshot result.abm
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var parser: dsl.Parser = .{ .allocator = arena.allocator(), .source = source };
    const script = try parser.parse();

    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(testing.io, ".scratch", .default_dir);

    var fake: Fake = .{};
    var machine: runner.Runner(Fake) = .{
        .backend = &fake,
        .allocator = testing.allocator,
        .output = .{ .io = testing.io, .dir = temp.dir },
        .timeouts = .{},
    };
    try machine.run(script, 100);

    try testing.expect(fake.ms >= 20 + 64);
    try testing.expectEqual(dsl.Delta{ .x = 300, .y = -62 }, fake.delta);
    try testing.expectEqual(dsl.Delta{ .x = -2, .y = 1 }, fake.wheel_delta);
    try testing.expectEqual(4, fake.transitions);
    try testing.expectEqual(6, fake.key_changes);
    try testing.expectEqualStrings("Return", fake.key_events[5].name);

    const screenshot = try temp.dir.readFileAlloc(testing.io, "result.abm", testing.allocator, .limited(32));
    defer testing.allocator.free(screenshot);
    try testing.expectEqualSlices(u8, &.{ 0x74, 0x8b, 0x19, 0x48, 1, 0, 1, 0, 0, 0, 0, 0, 63 }, screenshot);
}

test "type sends interleaved text and named keys in script order" {
    const source =
        \\type f3, "foo", tab, tab, Return, "hello", tab
        \\type f4 tab
        \\type "a","b"
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var parser: dsl.Parser = .{ .allocator = arena.allocator(), .source = source };
    const script = try parser.parse();

    var fake: Fake = .{};
    var machine: runner.Runner(Fake) = .{
        .backend = &fake,
        .allocator = testing.allocator,
        .output = .{ .io = testing.io, .dir = std.Io.Dir.cwd() },
        .timeouts = .{},
    };
    try machine.run(script, 100);

    const expected = [_][]const u8{
        "f3",
        "f",
        "o",
        "o",
        "tab",
        "tab",
        "Return",
        "h",
        "e",
        "l",
        "l",
        "o",
        "tab",
        "f4",
        "tab",
        "a",
        "b",
    };

    try testing.expectEqual(expected.len * 2, fake.key_changes);
    for (expected, 0..) |name, index| {
        const press = fake.key_events[index * 2];
        const release = fake.key_events[index * 2 + 1];

        try testing.expectEqualStrings(name, press.name);
        try testing.expectEqualStrings(name, release.name);
        try testing.expect(press.down);
        try testing.expect(!release.down);
    }
}

test "barrier, startup, console, and script deadlines give distinct failures" {
    const cases = [_]struct { source: []const u8, console: []const u8, err: anyerror }{
        .{
            .source = "barrier\nassert console \"boot\"\n",
            .console = "boot classic desktop ready!",
            .err = error.ConsoleAssertionFailed,
        },
        .{ .source = "", .console = "boot", .err = error.BootTimeout },
        .{ .source = "wait \"never\"\n", .console = "classic desktop ready!", .err = error.ConsoleTimeout },
        .{ .source = "wait 1s\n", .console = "classic desktop ready!", .err = error.ScriptTimeout },
        .{ .source = "wait \"READY!\"\n", .console = "classic desktop ready!", .err = error.ConsoleTimeout },
        .{ .source = "", .console = "boot Kernel Panic: fault", .err = error.KernelPanic },
        .{ .source = "", .console = "boot PANIC: fault", .err = error.KernelPanic },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for (cases) |case| {
        var fake: Fake = .{ .console = case.console, .later = "" };
        var machine: runner.Runner(Fake) = .{
            .backend = &fake,
            .allocator = testing.allocator,
            .output = .{ .io = testing.io, .dir = std.Io.Dir.cwd() },
            .timeouts = .{
                .console_wait = .from_milliseconds(25),
                .script = .from_milliseconds(50),
            },
        };

        var parser: dsl.Parser = .{ .allocator = arena.allocator(), .source = case.source };
        try testing.expectError(case.err, machine.run(try parser.parse(), 40));
    }
}

test "keymap inverses preserve guest layout and modifiers" {
    const de = try maps.translate(maps.get("de").?, "Z@", testing.allocator);
    defer testing.allocator.free(de);

    try testing.expectEqualStrings("y", de[0].key);
    try testing.expect(de[0].shift);
    try testing.expectEqualStrings("q", de[1].key);
    try testing.expect(de[1].altgr);

    const pl = try maps.translate(maps.get("pl").?, "Zą", testing.allocator);
    defer testing.allocator.free(pl);

    try testing.expectEqualStrings("z", pl[0].key);
    try testing.expectEqualStrings("a", pl[1].key);
    try testing.expect(pl[1].altgr);
    try testing.expectError(error.UnrepresentableText, maps.translate(maps.get("de").?, "a🙂", testing.allocator));
}

test "PPM conversion preserves dimensions and whitespace-valued pixels" {
    const rgb = try image.Rgb.from_ppm("P6\n# test\n2 1\n255\n\x20\x20\x20\xff\xff\xff");
    var storage: [14]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try rgb.write_abm(&out);

    try testing.expectEqualSlices(u8, &.{ 0x74, 0x8b, 0x19, 0x48, 2, 0, 1, 0, 0, 0, 0, 0, 8, 63 }, out.buffered());
    try testing.expectError(error.InvalidPpm, image.Rgb.from_ppm("P6\n1 1\n255\n\x00"));
}
