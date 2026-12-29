const std = @import("std");
const abi = @import("ashet-abi");
const hosted = @import("hosted.zig");
const config = @import("config.zig");
const input = @import("input.zig");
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
    const args = try coverage.argv(allocator, "/syslog", "/qmp", "/rpc");
    try testing.expectEqualDeep(&[_][]const u8{
        "qemu-system-riscv32",
        "-snapshot",
        "-plugin",
        "file=/one,, two/plugin.so,elf=/kernel=x.elf,out=/run/lcov.info,source_root=/source",
    }, args);
}

test "QEMU profile connects the named RPC chardev" {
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

    const enabled = try profile.argv(allocator, "/syslog", "/qmp", "/rpc");
    try testing.expectEqualStrings("-chardev", enabled[3]);
    try testing.expectEqualStrings("socket,id=rpc_dev,path=/rpc,server=off", enabled[4]);
    try testing.expectEqualStrings("virtserialport,chardev=rpc_dev", enabled[6]);
}

test "QEMU profile requires syslog, QMP, and RPC and rejects duplicate placeholders" {
    const base = "[system]\ndriver=qemu\ntarget=rv32-qemu-virt\n[qemu]\nexe=qemu\n";
    const cases = [_]struct { source: []const u8, err: anyerror, line: usize }{
        .{ .source = base ++ "arg=-qmp $QMP\n", .err = error.MissingSyslog, .line = 6 },
        .{ .source = base ++ "arg=-serial $SYSLOG\n", .err = error.MissingQmp, .line = 6 },
        .{ .source = base ++ "arg=$SYSLOG $QMP\n", .err = error.MissingRpc, .line = 6 },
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
    const backend = "[qemu]\nexe=qemu\narg=$SYSLOG $QMP $RPC\n";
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
    const args = try profile.hosted_argv(allocator, mode, .{ .ip4 = .loopback(53001) }, .{ .ip4 = .loopback(53002) }, 53003);
    const expected = [_][]const u8{
        "./hosted kernel",
        "--no-color",
        "drive;disk image;ro",
        "input;tcp;127.0.0.1;53001",
        "video;tcp;640;400;127.0.0.1;53002",
        "serial;dummy",
        "serial;tcp;127.0.0.1;53003",
    };

    try testing.expectEqual(expected.len, args.len);
    for (expected, args) |argument, actual| {
        try testing.expectEqualStrings(argument, actual);
    }
    try testing.expectEqualStrings("kernel.elf", profile.symbols.get("kernel").?);

    const ipv6_args = try profile.hosted_argv(allocator, mode, .{ .ip6 = .loopback(53001) }, .{ .ip6 = .loopback(53002) }, 53003);
    try testing.expectEqualDeep(&[_][]const u8{ "input;tcp;::1;53001", "video;tcp;640;400;::1;53002" }, ipv6_args[3..5]);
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
        "serial;dummy",
        "serial;tcp;127.0.0.1;53003",
    };
    const wine_args = [_][]const u8{"wine"} ++ native_args;
    try testing.expectEqualDeep(&native_args, try profile.hosted_argv(allocator, windows_mode, .{ .ip4 = .loopback(53001) }, .{ .ip4 = .loopback(53002) }, 53003));
    try testing.expectEqualDeep(&wine_args, try profile.hosted_argv(allocator, linux_mode, .{ .ip4 = .loopback(53001) }, .{ .ip4 = .loopback(53002) }, 53003));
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

// Model time and console output without launching a guest.
const Fake = struct {
    pub const health_interval_ms = 250;

    const KeyEvent = struct {
        usage: abi.KeyUsageCode,
        down: bool,
    };

    ms: i64 = 0,
    real_clock: bool = false,
    console: []const u8 = "boot\nmain: start application successfully loaded!\ntick",
    later: []const u8 = "\ntick\nfresh\n100ms",
    later_ms: i64 = 20,

    delta: input.Delta = .{ .x = 0, .y = 0 },
    wheel_delta: input.Delta = .{ .x = 0, .y = 0 },
    transitions: usize = 0,
    captures: usize = 0,
    screen: image.Ashet = .{ .width = 1, .height = 1, .pixels = &.{63} },
    key_changes: usize = 0,
    key_events: [64]KeyEvent = undefined,

    pub fn now(self: *Fake) i64 {
        return if (self.real_clock)
            std.Io.Clock.awake.now(testing.io).toMilliseconds()
        else
            self.ms;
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

    pub fn motion(self: *Fake, delta: input.Delta, _: i64) !void {
        try testing.expect(@abs(delta.x) <= 127 and @abs(delta.y) <= 127);
        self.delta.x += delta.x;
        self.delta.y += delta.y;
    }

    pub fn wheel(self: *Fake, delta: input.Delta, _: i64) !void {
        self.wheel_delta.x += delta.x;
        self.wheel_delta.y += delta.y;
    }

    pub fn button(self: *Fake, _: input.Button, _: bool, _: i64) !void {
        self.transitions += 1;
    }

    pub fn validate_key(_: *Fake, _: abi.KeyUsageCode) !void {}

    pub fn key(self: *Fake, usage: abi.KeyUsageCode, down: bool, _: i64) !void {
        self.key_events[self.key_changes] = .{ .usage = usage, .down = down };
        self.key_changes += 1;
    }

    pub fn capture(self: *Fake, allocator: std.mem.Allocator, _: i64) !image.Capture {
        self.captures += 1;
        var frame = self.screen;
        const bytes = try allocator.dupe(u8, frame.pixels);
        frame.pixels = bytes;
        return .{ .frame = frame, .storage = bytes };
    }
};

fn run_test_script(vm: *lua.VM, program: []const u8, host: *runner.Runner(Fake), dir: std.Io.Dir, script_dir: []const u8) !void {
    try vm.compile(testing.allocator, "fixture.lua", program);
    try host.wait_for_boot(host.now() + 40);

    // These scripts use the ABI types without performing I/O through RPC.
    vm.client = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .connection = .{ .device = try dir.createFile(testing.io, "serial", .{ .read = true }) },
    };
    const deadline = host.now() + host.timeouts.script.milliseconds();
    try vm.execute(host, .@"arm-qemu-virt", script_dir, deadline);
    try host.check_script(deadline);
}

test "Lua boot, actions, and independent console cursors work across short reads" {
    const source =
        \\assert(rpc.target == "arm-qemu-virt" and rpc.platform == "arm")
        \\test.wait "loaded!"
        \\test.wait "tick"
        \\test.assert.console "main: start application"
        \\test.barrier()
        \\test.wait "tick"
        \\test.assert.console "fresh"
        \\test.wait_console "100ms"
        \\for _ = 1, 2 do
        \\    test.input.mouse.move(150, -31, "32ms")
        \\    test.input.mouse.left("down")
        \\    test.input.mouse.lmb("up")
        \\end
        \\test.mouse.scroll(2)
        \\test.input.mouse.scroll(-2, -1)
        \\test.keymap "de"
        \\test.input.type("H", ashet.KeyUsageCode.enter)
        \\test.screen.capture "nested/result.abm"
    ;

    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(testing.io, ".scratch", .default_dir);

    var fake: Fake = .{};
    var host: runner.Runner(Fake) = .{
        .backend = &fake,
        .allocator = testing.allocator,
        .output = .{ .io = testing.io, .dir = temp.dir },
        .timeouts = .{},
    };
    var vm: lua.VM = .{};
    defer vm.deinit();
    try run_test_script(&vm, source, &host, temp.dir, ".");

    try testing.expect(fake.ms >= 20 + 64);
    try testing.expectEqual(input.Delta{ .x = 300, .y = -62 }, fake.delta);
    try testing.expectEqual(input.Delta{ .x = -2, .y = 1 }, fake.wheel_delta);
    try testing.expectEqual(4, fake.transitions);
    try testing.expectEqual(6, fake.key_changes);
    try testing.expectEqual(abi.KeyUsageCode.enter, fake.key_events[5].usage);

    const screenshot = try temp.dir.readFileAlloc(testing.io, "nested/result.abm", testing.allocator, .limited(32));
    defer testing.allocator.free(screenshot);
    try testing.expectEqualSlices(u8, &.{ 0x74, 0x8b, 0x19, 0x48, 1, 0, 1, 0, 0, 0, 0, 0, 63 }, screenshot);
}

test "Lua types interleaved literal text and ABI keys in script order" {
    const source =
        \\local keys = ashet.KeyUsageCode
        \\test.input.type(keys.f3, "foo", keys.tab, keys.tab, keys.enter, "hello", keys.tab)
        \\test.input.type(keys.f4, keys.tab)
        \\test.input.type("a", "b")
    ;

    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var fake: Fake = .{};
    var host: runner.Runner(Fake) = .{
        .backend = &fake,
        .allocator = testing.allocator,
        .output = .{ .io = testing.io, .dir = temp.dir },
        .timeouts = .{},
    };
    var vm: lua.VM = .{};
    defer vm.deinit();
    try run_test_script(&vm, source, &host, temp.dir, ".");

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

test "Lua resolves modules from the main script directory" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(testing.io, .{
        .sub_path = "fixture_helper.lua",
        .data = "return { check = function() test.assert.console('boot') end }\n",
    });
    const path = try temp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);

    var fake: Fake = .{};
    var host: runner.Runner(Fake) = .{
        .backend = &fake,
        .allocator = testing.allocator,
        .output = .{ .io = testing.io, .dir = temp.dir },
        .timeouts = .{},
    };
    var vm: lua.VM = .{};
    defer vm.deinit();
    try run_test_script(&vm, "require('fixture_helper').check()", &host, temp.dir, path);
}

test "Lua syntax errors report the file and line before execution" {
    var vm: lua.VM = .{};
    defer vm.deinit();
    try testing.expectError(error.LuaError, vm.compile(testing.allocator, "nested/invalid.lua", "local value = 10\nlocal = 0"));
    try testing.expect(std.mem.indexOf(u8, vm.error_detail().?, "nested/invalid.lua:2:") != null);
}

test "Lua rejects invalid input before sending any events for the call" {
    const cases = [_]struct { source: []const u8, detail: []const u8 }{
        .{ .source = "test.screen.capture()", .detail = "InvalidArgumentCount" },
        .{ .source = "test.assert.screen.contains('a.gif', 1)", .detail = "InvalidArgumentCount" },
        .{ .source = "test.input.type('before', 3)", .detail = "ExpectedEnumValue" },
        .{ .source = "test.input.type('before', ashet.FileSystemId.system)", .detail = "WrongEnumType" },
        .{ .source = "test.input.type('before', '🙂')", .detail = "UnrepresentableText" },
        .{ .source = "test.mouse.scroll(1, 2, 3)", .detail = "InvalidArgumentCount" },
        .{ .source = "test.mouse.left('press')", .detail = "ExpectedButtonState" },
        .{ .source = "test.mouse.move(1, 2, '1.5s')", .detail = "InvalidDuration" },
        .{ .source = "test.wait '4294967296ms'", .detail = "InvalidDuration" },
    };

    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    for (cases) |case| {
        var fake: Fake = .{};
        var host: runner.Runner(Fake) = .{
            .backend = &fake,
            .allocator = testing.allocator,
            .output = .{ .io = testing.io, .dir = temp.dir },
            .timeouts = .{},
        };
        var vm: lua.VM = .{};
        defer vm.deinit();
        try testing.expectError(error.LuaError, run_test_script(&vm, case.source, &host, temp.dir, "."));
        const detail = vm.error_detail().?;
        try testing.expect(std.mem.indexOf(u8, detail, case.detail) != null);
        try testing.expect(std.mem.indexOf(u8, detail, "fixture.lua:1:") != null);
        try testing.expect(std.mem.indexOf(u8, detail, "stack traceback:") != null);
        try testing.expectEqual(0, fake.key_changes);
        try testing.expectEqual(0, fake.transitions);
        try testing.expectEqual(0, fake.captures);
        try testing.expectEqual(input.Delta{ .x = 0, .y = 0 }, fake.delta);
        try testing.expectEqual(input.Delta{ .x = 0, .y = 0 }, fake.wheel_delta);
    }
}

test "Lua screenshots reject traversal and runner paths" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var fake: Fake = .{};
    var host: runner.Runner(Fake) = .{
        .backend = &fake,
        .allocator = testing.allocator,
        .output = .{ .io = testing.io, .dir = temp.dir },
        .timeouts = .{},
    };
    var vm: lua.VM = .{};
    defer vm.deinit();
    try run_test_script(&vm,
        \\for _, path in ipairs({ "../outside.gif", "/outside.abm", ".scratch/x.abm", "console.log" }) do
        \\    local ok, err = pcall(test.screen.capture, path)
        \\    assert(not ok and err:find("InvalidScreenshotPath", 1, true))
        \\end
        \\for _, path in ipairs({ "missing", "image.png" }) do
        \\    local ok, err = pcall(test.screen.capture, path)
        \\    assert(not ok and err:find("UnsupportedImageFormat", 1, true))
        \\end
    , &host, temp.dir, ".");
    try testing.expectEqual(0, fake.captures);
}

test "Lua captures and checks both formats relative to the correct directories" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(testing.io, ".scratch", .default_dir);
    const root = try temp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var fake: Fake = .{ .screen = .{ .width = 2, .height = 2, .pixels = &.{ 0, 7, 63, 255 } } };
    var host: runner.Runner(Fake) = .{
        .backend = &fake,
        .allocator = testing.allocator,
        .output = .{ .io = testing.io, .dir = temp.dir },
        .timeouts = .{},
    };
    {
        var vm: lua.VM = .{};
        defer vm.deinit();
        try run_test_script(&vm,
            \\assert(test.screenshot == nil)
            \\test.screen.capture "references/pattern.abm"
            \\test.screen.capture "references/pattern.gif"
        , &host, temp.dir, ".");
    }

    const script_dir = try temp.dir.realPathFileAlloc(testing.io, "references", testing.allocator);
    defer testing.allocator.free(script_dir);
    for ([_][]const u8{ "references/pattern.abm", "references/pattern.gif" }) |path| {
        const result = try image.read_reference(testing.allocator, testing.io, root, path);
        defer result.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, fake.screen.pixels, result.frame.pixels);
    }
    try temp.dir.writeFile(testing.io, .{ .sub_path = "references/invalid.gif", .data = "bad header" });
    try temp.dir.writeFile(testing.io, .{ .sub_path = "references/invalid.abm", .data = "bad header" });
    fake.screen = .{ .width = 4, .height = 3, .pixels = &.{ 1, 2, 3, 4, 5, 6, 0, 7, 8, 9, 63, 255 } };
    {
        var vm: lua.VM = .{};
        defer vm.deinit();
        try run_test_script(&vm,
            \\local x, y = test.assert.screen.contains "pattern.gif"
            \\assert(x == 2 and y == 1)
            \\local ax, ay = test.assert.screen.contains "pattern.abm"
            \\assert(ax == x and ay == y)
            \\local function check_error(path, reason)
            \\    local ok, err = pcall(test.assert.screen.contains, path)
            \\    assert(not ok and err:find(reason, 1, true) and err:find(path, 1, true))
            \\end
            \\check_error("missing.gif", "FileNotFound")
            \\check_error("invalid.gif", "InvalidGif")
            \\check_error("invalid.abm", "InvalidAbm")
            \\check_error("pattern.png", "UnsupportedImageFormat")
        , &host, temp.dir, script_dir);
    }
    try testing.expectEqual(4, fake.captures);

    fake.screen.pixels = &.{ 1, 2, 3, 4, 5, 6, 0, 7, 8, 9, 63, 254 };
    var vm: lua.VM = .{};
    defer vm.deinit();
    try testing.expectError(error.LuaError, run_test_script(&vm,
        \\test.assert.screen.contains "pattern.gif"
    , &host, temp.dir, script_dir));
    try testing.expect(std.mem.indexOf(u8, vm.error_detail().?, "test.assert.screen.contains: ScreenAssertionFailed for \"pattern.gif\"") != null);
    try testing.expectEqual(5, fake.captures);
}

test "screen matches exact rectangles at every edge without wrapping or skipping overlaps" {
    const frame: image.Ashet = .{ .width = 4, .height = 4, .pixels = &.{
        0,  0,  0,  1,
        2,  3,  4,  5,
        6,  7,  8,  9,
        10, 11, 12, 13,
    } };
    const Position = image.Position;
    try testing.expectEqual(Position{ .x = 0, .y = 0 }, frame.find(frame));
    try testing.expectEqual(Position{ .x = 3, .y = 3 }, frame.find(.{ .width = 1, .height = 1, .pixels = &.{13} }));
    try testing.expectEqual(Position{ .x = 0, .y = 0 }, frame.find(.{ .width = 2, .height = 2, .pixels = &.{ 0, 0, 2, 3 } }));
    try testing.expectEqual(Position{ .x = 1, .y = 0 }, frame.find(.{ .width = 2, .height = 2, .pixels = &.{ 0, 0, 3, 4 } }));
    try testing.expectEqual(Position{ .x = 1, .y = 1 }, frame.find(.{ .width = 2, .height = 2, .pixels = &.{ 3, 4, 7, 8 } }));
    try testing.expectEqual(Position{ .x = 2, .y = 2 }, frame.find(.{ .width = 2, .height = 2, .pixels = &.{ 8, 9, 12, 13 } }));
    try testing.expectEqual(null, frame.find(.{ .width = 2, .height = 1, .pixels = &.{ 5, 6 } }));
    try testing.expectEqual(null, frame.find(.{ .width = 2, .height = 2, .pixels = &.{ 8, 9, 12, 14 } }));
    try testing.expectEqual(null, frame.find(.{ .width = 5, .height = 1, .pixels = &.{ 0, 0, 0, 1, 2 } }));
    try testing.expectEqual(null, frame.find(.{ .width = 1, .height = 5, .pixels = &.{ 0, 2, 6, 10, 0 } }));

    const repeated: image.Ashet = .{ .width = 4, .height = 2, .pixels = &.{ 0, 1, 1, 0, 1, 0, 0, 0 } };
    try testing.expectEqual(Position{ .x = 1, .y = 0 }, repeated.find(.{ .width = 1, .height = 1, .pixels = &.{1} }));
}

test "barrier, startup, console, and script deadlines give distinct failures" {
    const cases = [_]struct { source: []const u8, console: []const u8, err: anyerror, detail: ?[]const u8 = null }{
        .{
            .source = "test.barrier()\ntest.assert.console 'boot'\n",
            .console = "boot main: start application successfully loaded!",
            .err = error.LuaError,
            .detail = "ConsoleAssertionFailed looking for \"boot\"",
        },
        .{ .source = "", .console = "boot", .err = error.BootTimeout },
        .{ .source = "test.wait 'never'", .console = runner.ready_marker, .err = error.LuaError, .detail = "ConsoleTimeout looking for \"never\"" },
        .{ .source = "test.wait '1s'", .console = runner.ready_marker, .err = error.ScriptTimeout },
        .{ .source = "test.wait 'LOADED!'", .console = runner.ready_marker, .err = error.LuaError, .detail = "ConsoleTimeout" },
        .{ .source = "", .console = "boot Kernel Panic: fault", .err = error.KernelPanic },
        .{ .source = "", .console = "boot PANIC: fault", .err = error.KernelPanic },
    };

    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    for (cases) |case| {
        var fake: Fake = .{ .console = case.console, .later = "" };
        var host: runner.Runner(Fake) = .{
            .backend = &fake,
            .allocator = testing.allocator,
            .output = .{ .io = testing.io, .dir = temp.dir },
            .timeouts = .{
                .console_wait = .from_milliseconds(25),
                .script = .from_milliseconds(50),
            },
        };
        var vm: lua.VM = .{};
        defer vm.deinit();
        try testing.expectError(case.err, run_test_script(&vm, case.source, &host, temp.dir, "."));
        if (case.detail) |detail| {
            try testing.expect(std.mem.indexOf(u8, vm.error_detail().?, detail) != null);
        }
    }
}

test "Lua instruction hook enforces the deadline inside a protected call" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var fake: Fake = .{ .real_clock = true };
    var host: runner.Runner(Fake) = .{
        .backend = &fake,
        .allocator = testing.allocator,
        .output = .{ .io = testing.io, .dir = temp.dir },
        .timeouts = .{ .script = .from_milliseconds(50) },
    };
    var vm: lua.VM = .{};
    defer vm.deinit();
    try testing.expectError(error.ScriptTimeout, run_test_script(&vm, "pcall(function() while true do end end)", &host, temp.dir, "."));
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
    var ppm = "P6\n# test\n2 1\n255\n\x20\x20\x20\xff\xff\xff".*;
    const frame = try image.from_ppm(&ppm);
    var storage: [14]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try frame.write_abm(&out);

    try testing.expectEqualSlices(u8, &.{ 0x74, 0x8b, 0x19, 0x48, 2, 0, 1, 0, 0, 0, 0, 0, 8, 63 }, out.buffered());
    var truncated = "P6\n1 1\n255\n\x00".*;
    try testing.expectError(error.InvalidPpm, image.from_ppm(&truncated));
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
