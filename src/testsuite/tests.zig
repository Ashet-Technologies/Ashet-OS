const std = @import("std");
const abi = @import("ashet-abi");
const hosted = @import("hosted.zig");
const config = @import("config.zig");
const dsl = @import("dsl.zig");
const duration = @import("duration.zig");
const runner = @import("runner.zig");
const maps = @import("keymaps");
const image = @import("image.zig");
const lua = @import("lua.zig");

const testing = std.testing;

test "durations parse seconds and milliseconds within the u32 range" {
    try testing.expectEqual(duration.Duration.zero, try duration.Duration.parse("0ms"));
    try testing.expectEqual(duration.Duration.from_milliseconds(250), try duration.Duration.parse("250ms"));
    try testing.expectEqual(duration.Duration.from_milliseconds(5000), try duration.Duration.parse("5s"));
    try testing.expectEqual(
        duration.Duration.from_milliseconds(std.math.maxInt(u32)),
        try duration.Duration.parse("4294967295ms"),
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
        try testing.expectError(error.InvalidDuration, duration.Duration.parse(text));
    }
}

test "QEMU profile preserves argument order and symbol paths" {
    const source =
        \\# BIOS profile
        \\[system]
        \\driver=qemu # backend
        \\target="x86-pc-generic"
        \\[qemu] # arguments
        \\exe="./tools/my qemu"
        \\arg=-serial $SYSLOG
        \\arg=-serial $RPC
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
    try testing.expectEqual(config.Target.@"x86-pc-generic", profile.target);
    try testing.expectEqual(abi.Platform.x86, profile.target.get_platform());
    try testing.expect(profile.has_rpc);
    const args = try profile.argv(allocator, "/syslog", "/qmp", "/rpc");

    const expected = [_][]const u8{
        "./tools/my qemu",
        "-serial",
        "unix:/syslog,server=off",
        "-serial",
        "unix:/rpc,server=off",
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
    var without_rpc = expected;
    without_rpc[4] = "null";
    try testing.expectEqualDeep(&without_rpc, try profile.argv(allocator, "/syslog", "/qmp", null));

    try testing.expectEqual(2, profile.symbols.count());
    try testing.expectEqualStrings("debug/init # test.elf", profile.symbols.get("init.ashex").?);
    try testing.expectEqualStrings("debug/kernel.elf", profile.symbols.get("kernel").?);
}

test "QEMU coverage paths form one argument with QEMU comma escaping" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const profile: config.Config = .{
        .driver = .qemu,
        .target = .@"rv32-qemu-virt",
        .executable = "qemu-system-riscv32",
        .args = &.{.{ .literal = "-snapshot" }},
        .symbols = .empty,
    };
    const coverage = try profile.with_coverage(allocator, "/one, two/plugin.so", "/kernel=x.elf", "/run/lcov.info", "/source");
    const args = try coverage.argv(allocator, "/syslog", "/qmp", null);
    try testing.expectEqualDeep(&[_][]const u8{
        "qemu-system-riscv32",
        "-snapshot",
        "-plugin",
        "file=/one,, two/plugin.so,elf=/kernel=x.elf,out=/run/lcov.info,source_root=/source",
    }, args);
}

test "QEMU profile defines the named RPC chardev with or without a Lua client" {
    const source =
        \\[system]
        \\driver=qemu
        \\target=rv32-qemu-virt
        \\[qemu]
        \\exe=qemu
        \\arg=-serial $SYSLOG
        \\arg=-chardev $RPC,id=rpc_dev
        \\arg=-device virtserialport,chardev=rpc_dev
        \\arg=-qmp $QMP
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var parser: config.Parser = .{ .allocator = allocator, .source = source };
    const profile = try parser.parse();
    try testing.expect(profile.has_rpc);

    const enabled = try profile.argv(allocator, "/syslog", "/qmp", "/rpc");
    const disabled = try profile.argv(allocator, "/syslog", "/qmp", null);
    try testing.expectEqualStrings("-chardev", enabled[3]);
    try testing.expectEqualStrings("socket,id=rpc_dev,path=/rpc,server=off", enabled[4]);
    try testing.expectEqualStrings("null,id=rpc_dev", disabled[4]);
    try testing.expectEqualStrings("virtserialport,chardev=rpc_dev", enabled[6]);
    try testing.expectEqualStrings(enabled[6], disabled[6]);
}

test "QEMU profile requires syslog and QMP and rejects duplicate placeholders" {
    const base = "[system]\ndriver=qemu\ntarget=rv32-qemu-virt\n[qemu]\nexe=qemu\n";
    const cases = [_]struct { source: []const u8, err: anyerror, line: usize }{
        .{ .source = base ++ "arg=-qmp $QMP\n", .err = error.MissingSyslog, .line = 6 },
        .{ .source = base ++ "arg=-serial $SYSLOG\n", .err = error.MissingQmp, .line = 6 },
        .{ .source = base ++ "arg=$SYSLOG\narg=$SYSLOG\n", .err = error.DuplicateSyslog, .line = 7 },
        .{ .source = base ++ "arg=$QMP $QMP\n", .err = error.DuplicateQmp, .line = 6 },
        .{ .source = base ++ "arg=$RPC $RPC\n", .err = error.DuplicateRpc, .line = 6 },
        .{ .source = base ++ "arg=$RPC $RPC,id=rpc_dev\n", .err = error.DuplicateRpc, .line = 6 },
        .{ .source = base ++ "arg=$RPC,id=\n", .err = error.InvalidRpcChardevId, .line = 6 },
        .{ .source = base ++ "arg=$RPC,id=rpc_dev,server=on\n", .err = error.InvalidRpcChardevId, .line = 6 },
        .{ .source = base ++ "arg=\"disk path\n", .err = error.UnclosedQuote, .line = 6 },
        .{ .source = base ++ "arg= # no arguments\n", .err = error.ExpectedArgument, .line = 6 },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for (cases) |case| {
        var parser: config.Parser = .{ .allocator = arena.allocator(), .source = case.source };

        try testing.expectError(case.err, parser.parse());
        try testing.expectEqual(case.line, parser.error_line);
    }
}

test "profiles require one valid Ashet OS target identifier" {
    const system = "[system]\ndriver=qemu\n";
    const backend = "[qemu]\nexe=qemu\narg=$SYSLOG $QMP\n";
    const cases = [_]struct { target: []const u8, err: anyerror }{
        .{ .target = "", .err = error.MissingTarget },
        .{ .target = "target=x86\n", .err = error.InvalidTarget },
        .{ .target = "target=x86-pc-generic-uefi\n", .err = error.InvalidTarget },
        .{ .target = "target=arm-qemu-virt\ntarget=rv32-qemu-virt\n", .err = error.DuplicateTarget },
    };

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        var parser: config.Parser = .{ .allocator = arena.allocator(), .source = try std.mem.concat(arena.allocator(), u8, &.{ system, case.target, backend }) };
        try testing.expectError(case.err, parser.parse());
    }
}

test "Lua sees the configured target and its platform without a guest connection" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(testing.io, .{
        .sub_path = "metadata.lua",
        .data = "assert(rpc.target == 'arm-qemu-virt' and rpc.platform == 'arm')\n",
    });
    const path = try temp.dir.realPathFileAlloc(testing.io, "metadata.lua", testing.allocator);
    defer testing.allocator.free(path);

    var vm: lua.VM = .{ .target = .@"arm-qemu-virt" };
    defer vm.deinit();
    try vm.execute(testing.io, testing.allocator, ".", .{ .lua_load = path }, std.math.maxInt(i64));
}

test "hosted profile appends the native transport arguments in order" {
    const source =
        \\[system]
        \\driver=hosted
        \\target=x86-hosted-linux
        \\[hosted]
        \\exe="./hosted kernel"
        \\size=640x400
        \\arg="drive;disk image;ro"
        \\[symbols]
        \\kernel=kernel.elf
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var parser: config.Parser = .{ .allocator = allocator, .source = source };
    const profile = try parser.parse();
    try testing.expectEqual(config.Hosted.Os.linux, profile.driver.hosted.os);
    try testing.expectEqual(null, profile.driver.hosted.launch_mode(.windows));
    const mode = profile.driver.hosted.launch_mode(.linux).?;
    try testing.expectEqual(config.Hosted.LaunchMode.native_linux, mode);
    const args = try profile.hosted_argv(allocator, mode, .{ .ip4 = .loopback(53001) }, .{ .ip4 = .loopback(53002) }, null);
    const expected = [_][]const u8{
        "./hosted kernel",
        "--no-color",
        "drive;disk image;ro",
        "input;tcp;127.0.0.1;53001",
        "video;tcp;640;400;127.0.0.1;53002",
    };

    try testing.expectEqual(expected.len, args.len);
    for (expected, args) |argument, actual| {
        try testing.expectEqualStrings(argument, actual);
    }
    try testing.expectEqualStrings("kernel.elf", profile.symbols.get("kernel").?);

    const rpc_args = try profile.hosted_argv(allocator, mode, .{ .ip4 = .loopback(53001) }, .{ .ip4 = .loopback(53002) }, 53003);
    try testing.expectEqualDeep(&expected, rpc_args[0..expected.len]);
    try testing.expectEqualDeep(&[_][]const u8{ "serial;dummy", "serial;tcp;127.0.0.1;53003" }, rpc_args[expected.len..]);

    const ipv6_args = try profile.hosted_argv(allocator, mode, .{ .ip6 = .loopback(53001) }, .{ .ip6 = .loopback(53002) }, null);
    try testing.expectEqualDeep(&[_][]const u8{ "input;tcp;::1;53001", "video;tcp;640;400;::1;53002" }, ipv6_args[expected.len - 2 ..]);
}

test "Windows hosted profile uses Wine on Linux and launches directly on Windows" {
    const source =
        \\[system]
        \\driver=hosted
        \\target=x86-hosted-windows
        \\[hosted]
        \\os="windows" # target OS
        \\exe="./hosted kernel.exe"
        \\size=640x400
        \\arg="drive;disk image;ro"
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var parser: config.Parser = .{ .allocator = allocator, .source = source };
    const profile = try parser.parse();
    try testing.expectEqual(config.Hosted.Os.windows, profile.driver.hosted.os);
    const linux_mode = profile.driver.hosted.launch_mode(.linux).?;
    const windows_mode = profile.driver.hosted.launch_mode(.windows).?;
    try testing.expectEqual(config.Hosted.LaunchMode.wine, linux_mode);
    try testing.expectEqual(config.Hosted.LaunchMode.native_windows, windows_mode);

    const native_args = [_][]const u8{
        "./hosted kernel.exe",
        "--no-color",
        "drive;disk image;ro",
        "input;tcp;127.0.0.1;53001",
        "video;tcp;640;400;127.0.0.1;53002",
    };
    const wine_args = [_][]const u8{"wine"} ++ native_args;
    try testing.expectEqualDeep(&native_args, try profile.hosted_argv(allocator, windows_mode, .{ .ip4 = .loopback(53001) }, .{ .ip4 = .loopback(53002) }, null));
    try testing.expectEqualDeep(&wine_args, try profile.hosted_argv(allocator, linux_mode, .{ .ip4 = .loopback(53001) }, .{ .ip4 = .loopback(53002) }, null));
}

test "hosted profile checks dimensions and rejects QEMU placeholders" {
    const base = "[system]\ndriver=hosted\ntarget=x86-hosted-linux\n[hosted]\nexe=kernel.elf\n";
    const cases = [_]struct { source: []const u8, err: anyerror }{
        .{ .source = base, .err = error.MissingScreenSize },
        .{ .source = base ++ "os=windows\n", .err = error.MissingScreenSize },
        .{ .source = base ++ "os=freebsd\n", .err = error.InvalidHostedOs },
        .{ .source = base ++ "os=windows\nos=macos\n", .err = error.DuplicateHostedOs },
        .{ .source = base ++ "size=640x0\n", .err = error.InvalidScreenSize },
        .{ .source = base ++ "size=640x400x1\n", .err = error.InvalidScreenSize },
        .{ .source = base ++ "size=32768x32768\n", .err = error.InvalidScreenSize },
        .{ .source = base ++ "size=640x400\nsize=320x200\n", .err = error.DuplicateScreenSize },
        .{ .source = base ++ "size=640x400\narg=$QMP\n", .err = error.UnexpectedQmp },
        .{ .source = base ++ "size=640x400\narg=$SYSLOG\n", .err = error.UnexpectedSyslog },
        .{ .source = base ++ "size=640x400\narg=$RPC\n", .err = error.UnexpectedRpc },
        .{ .source = base ++ "[qemu]\n", .err = error.ConflictingBackendSections },
        .{ .source = "[system]\ndriver=hosted\ntarget=x86-hosted-linux\n[qemu]\nexe=qemu\n", .err = error.MissingBackendSection },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for (cases) |case| {
        var parser: config.Parser = .{ .allocator = arena.allocator(), .source = case.source };
        try testing.expectError(case.err, parser.parse());
    }
}

test "hosted input protocol encodes Ashet codes and both signed scroll axes" {
    try testing.expectEqual([8]u8{ 1, 1, 0x28, 0, 0, 0, 0, 0 }, hosted.input_record(.key, true, @backingInt(abi.KeyUsageCode.enter), 0));
    try testing.expectEqual([8]u8{ 2, 0, 0x81, 0xff, 32, 0, 0, 0 }, hosted.input_record(.motion, false, -127, 32));
    try testing.expectEqual([8]u8{ 3, 0, 1, 0, 0, 0, 0, 0 }, hosted.input_record(.button, false, @backingInt(abi.MouseButton.left), 0));
    try testing.expectEqual([8]u8{ 4, 0, 0xff, 0xff, 1, 0, 0, 0 }, hosted.input_record(.scroll, false, -1, 1));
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
        \\type "Hello, \"World\" #1" enter
        \\screenshot "nested/my photo.abm"
        \\repeat 2 {
        \\  lua-load "./fixture file.lua"
        \\  lua-call check "" 42 "hello world"
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var parser: dsl.Parser = .{ .allocator = arena.allocator(), .source = source };
    const script = try parser.parse();

    try testing.expectEqual(7, script.len);
    try testing.expectEqual(duration.Duration.from_milliseconds(5000), script[0].action.delay);

    const outer = script[1].action.repeat.body;
    const inner = outer[0].action.repeat.body;
    try testing.expectEqual(.left, inner[0].action.button.button);
    try testing.expectEqual(-50, outer[1].action.move.delta.y);
    try testing.expectEqual(duration.Duration.from_milliseconds(250), outer[1].action.move.duration);

    try testing.expectEqual(dsl.Delta{ .x = 0, .y = 50 }, script[2].action.scroll);
    try testing.expectEqual(dsl.Delta{ .x = 50, .y = 25 }, script[3].action.scroll);

    const inputs = script[4].action.type_text;
    try testing.expectEqual(2, inputs.len);
    try testing.expectEqualStrings("Hello, \"World\" #1", inputs[0].text);
    try testing.expectEqualStrings("enter", inputs[1].key);
    try testing.expectEqualStrings("nested/my photo.abm", script[5].action.screenshot);
    const lua_block = script[6].action.repeat.body;
    try testing.expect(dsl.uses_lua(script));
    try testing.expect(!dsl.uses_lua(script[0..6]));
    try testing.expectEqualStrings("./fixture file.lua", lua_block[0].action.lua_load);
    const call = lua_block[1].action.lua_call;
    try testing.expectEqualStrings("check", call.name);
    try testing.expectEqualDeep(&[_][]const u8{ "", "42", "hello world" }, call.args);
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

// Model time and console output without launching a guest.
const Fake = struct {
    pub const health_interval_ms = 250;

    const KeyEvent = struct {
        usage: abi.KeyUsageCode,
        down: bool,
    };

    ms: i64 = 0,
    console: []const u8 = "boot\nmain: start application successfully loaded!\ntick",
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

    pub fn validate_key(_: *Fake, _: abi.KeyUsageCode) !void {}

    pub fn key(self: *Fake, usage: abi.KeyUsageCode, down: bool, _: i64) !void {
        self.key_events[self.key_changes] = .{ .usage = usage, .down = down };
        self.key_changes += 1;
    }

    pub fn capture(_: *Fake, allocator: std.mem.Allocator, _: i64) !image.Capture {
        const bytes = try allocator.dupe(u8, &.{ 0xff, 0xff, 0xff });
        return .{ .frame = .{ .rgb = .{ .width = 1, .height = 1, .pixels = bytes } }, .storage = bytes };
    }
};

test "boot, actions, and independent console cursors work across short reads" {
    const source =
        \\wait "loaded!"
        \\wait "tick"
        \\assert console "main: start application"
        \\barrier
        \\wait "tick"
        \\assert console "fresh"
        \\repeat 2 {
        \\  mouse move 150 -31 32ms
        \\  mouse left down
        \\  mouse lmb up
        \\}
        \\mouse scroll -2 1
        \\type "H" enter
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
    try testing.expectEqual(abi.KeyUsageCode.enter, fake.key_events[5].usage);

    const screenshot = try temp.dir.readFileAlloc(testing.io, "result.abm", testing.allocator, .limited(32));
    defer testing.allocator.free(screenshot);
    try testing.expectEqualSlices(u8, &.{ 0x74, 0x8b, 0x19, 0x48, 1, 0, 1, 0, 0, 0, 0, 0, 63 }, screenshot);
}

test "type sends interleaved text and named keys in script order" {
    const source =
        \\type F3, "foo", tab, tab, enter, "hello", tab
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

    const expected = [_]abi.KeyUsageCode{
        .f3, .f, .o, .o, .tab, .tab, .enter, .h, .e, .l, .l, .o, .tab, .f4, .tab, .a, .b,
    };

    try testing.expectEqual(expected.len * 2, fake.key_changes);
    for (expected, 0..) |usage, index| {
        const press = fake.key_events[index * 2];
        const release = fake.key_events[index * 2 + 1];

        try testing.expectEqual(usage, press.usage);
        try testing.expectEqual(usage, release.usage);
        try testing.expect(press.down);
        try testing.expect(!release.down);
    }
}

test "type rejects key aliases before sending any events for the statement" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for ([_][]const u8{ "Return", "ret" }) |name| {
        const source = try std.fmt.allocPrint(arena.allocator(), "type \"before\" {s}\n", .{name});
        var parser: dsl.Parser = .{ .allocator = arena.allocator(), .source = source };
        const script = try parser.parse();

        var fake: Fake = .{};
        var machine: runner.Runner(Fake) = .{
            .backend = &fake,
            .allocator = testing.allocator,
            .output = .{ .io = testing.io, .dir = std.Io.Dir.cwd() },
            .timeouts = .{},
        };
        try testing.expectError(error.UnsupportedKey, machine.run(script, 100));
        try testing.expectEqual(0, fake.key_changes);
    }
}

test "barrier, startup, console, and script deadlines give distinct failures" {
    const cases = [_]struct { source: []const u8, console: []const u8, err: anyerror }{
        .{
            .source = "barrier\nassert console \"boot\"\n",
            .console = "boot main: start application successfully loaded!",
            .err = error.ConsoleAssertionFailed,
        },
        .{ .source = "", .console = "boot", .err = error.BootTimeout },
        .{ .source = "wait \"never\"\n", .console = "main: start application successfully loaded!", .err = error.ConsoleTimeout },
        .{ .source = "wait 1s\n", .console = "main: start application successfully loaded!", .err = error.ScriptTimeout },
        .{ .source = "wait \"LOADED!\"\n", .console = "main: start application successfully loaded!", .err = error.ConsoleTimeout },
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

test "hosted frame preserves exact palette bytes in ABM" {
    const size: config.ScreenSize = .{ .width = 2, .height = 1 };

    var reader: std.Io.Reader = .fixed(&.{ 2, 0, 1, 0, 0xff, 0x20, 2, 0, 1, 0, 0x0f, 0 });
    var pixels: [2]u8 = undefined;
    try testing.expect(try hosted.read_frame(&reader, size, &pixels));

    const frame: image.Ashet = .{ .width = size.width, .height = size.height, .pixels = &pixels };
    var storage: [14]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try frame.write_abm(&out);
    try testing.expectEqualSlices(u8, &.{ 0x74, 0x8b, 0x19, 0x48, 2, 0, 1, 0, 0, 0, 0, 0, 0xff, 0x20 }, out.buffered());
    try testing.expect(try hosted.read_frame(&reader, size, &pixels));
    try testing.expectEqual([2]u8{ 0x0f, 0 }, pixels);
    try testing.expect(!try hosted.read_frame(&reader, size, &pixels));

    reader = .fixed(&.{ 2, 0, 1 });
    try testing.expectError(error.TruncatedHostedFrame, hosted.read_frame(&reader, size, &pixels));
    reader = .fixed(&.{ 2, 0, 1, 0, 0xff });
    try testing.expectError(error.TruncatedHostedFrame, hosted.read_frame(&reader, size, &pixels));
    reader = .fixed(&.{ 1, 0, 1, 0 });
    try testing.expectError(error.InvalidHostedFrameSize, hosted.read_frame(&reader, size, &pixels));
}
