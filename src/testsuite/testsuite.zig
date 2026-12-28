//! Command-line entry point for running a test script with a launch profile.

const std = @import("std");
const builtin = @import("builtin");
const args_parser = @import("args");
const config = @import("config.zig");
const diagnostics = @import("diagnostics.zig");
const dsl = @import("dsl.zig");
const duration = @import("duration.zig");
const runner = @import("runner.zig");
const qemu = @import("qemu.zig");
const hosted = @import("hosted.zig");
const rpc = @import("remote-rpc-client");

const timeout_defaults: runner.Timeouts = .{};

const CliOptions = struct {
    help: bool = false,
    config: []const u8 = "",
    @"artifacts-dir": []const u8 = "zig-out/testsuite-runs",
    @"coverage-plugin": ?[]const u8 = null,
    @"boot-timeout": duration.Duration = timeout_defaults.boot,
    @"wait-timeout": duration.Duration = timeout_defaults.console_wait,
    @"script-timeout": duration.Duration = timeout_defaults.script,

    pub const shorthands = .{ .h = "help" };

    pub const meta = .{
        .usage_summary = "--config CONFIG [options] SCRIPT",
        .option_docs = .{
            .help = "Show this help",
            .config = "Required launch profile",
            .@"artifacts-dir" = "Artifact directory (default: zig-out/testsuite-runs)",
            .@"coverage-plugin" = "QEMU coverage plugin for the RV32 kernel (writes lcov.info)",
            .@"boot-timeout" = "Guest startup timeout (default: 60s)",
            .@"wait-timeout" = "Console wait timeout (default: 10s)",
            .@"script-timeout" = "Script timeout (default: 120s)",
        },
    };
};

const Options = struct {
    config_path: []const u8,
    script: []const u8,
    artifacts_dir: []const u8,
    coverage_plugin: ?[]const u8,
    timeouts: runner.Timeouts,

    fn from_cli(cli: CliOptions, positionals: []const [:0]const u8) !Options {
        if (cli.config.len == 0) {
            return error.MissingConfig;
        }
        if (cli.@"artifacts-dir".len == 0) {
            return error.EmptyOptionValue;
        }
        if (cli.@"coverage-plugin") |path| {
            if (path.len == 0) {
                return error.EmptyOptionValue;
            }
        }
        if (positionals.len == 0 or positionals[0].len == 0) {
            return error.MissingScript;
        }
        if (positionals.len != 1) {
            return error.ExtraScriptArgument;
        }

        // Scripts can request an instant action, but run deadlines must allow time to execute.
        if (cli.@"boot-timeout" == .zero or cli.@"wait-timeout" == .zero or cli.@"script-timeout" == .zero) {
            return error.InvalidDuration;
        }

        return .{
            .config_path = cli.config,
            .script = positionals[0],
            .artifacts_dir = cli.@"artifacts-dir",
            .coverage_plugin = cli.@"coverage-plugin",
            .timeouts = .{
                .boot = cli.@"boot-timeout",
                .console_wait = cli.@"wait-timeout",
                .script = cli.@"script-timeout",
            },
        };
    }
};

pub fn main(init: std.process.Init) !u8 {
    const cli = args_parser.parseForCurrentProcess(CliOptions, init, .print) catch {
        try print_help(init.io, .stderr());
        return 2;
    };
    defer cli.deinit();

    if (cli.options.help) {
        try print_help(init.io, .stdout());
        return 0;
    }

    const options = Options.from_cli(cli.options, cli.positionals) catch |err| {
        std.debug.print("testsuite: {t}\n", .{err});
        try print_help(init.io, .stderr());
        return 2;
    };

    run(init, options) catch |err| {
        if (err != error.Reported) {
            std.debug.print("testsuite: {t}\n", .{err});
        }
        return 1;
    };

    return 0;
}

fn print_help(io: std.Io, file: std.Io.File) !void {
    var writer = file.writerStreaming(io, &.{});
    try args_parser.printHelp(CliOptions, "testsuite", &writer.interface);
    try writer.interface.flush();
}

fn run(init: std.process.Init, options: Options) !void {
    const io = init.io;
    const allocator = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();

    // Validate the profile and script before creating artifacts or starting the guest.
    const profile_source = cwd.readFileAlloc(io, options.config_path, allocator, .unlimited) catch |err| {
        return diagnostics.path_error("read config", options.config_path, err);
    };
    var config_parser: config.Parser = .{ .allocator = allocator, .source = profile_source };
    var profile = config_parser.parse() catch |err| {
        std.debug.print("{s}:{d}: {t}\n", .{ options.config_path, config_parser.error_line, err });
        return error.Reported;
    };

    const coverage = if (options.coverage_plugin) |plugin| blk: {
        if (builtin.os.tag != .linux or profile.driver != .qemu) {
            std.debug.print("--coverage-plugin requires a QEMU profile on a Linux host\n", .{});
            return error.Reported;
        }
        const kernel = profile.symbols.get("kernel") orelse {
            std.debug.print("{s}: --coverage-plugin requires a kernel ELF in [symbols]\n", .{options.config_path});
            return error.Reported;
        };
        break :blk .{
            .plugin = cwd.realPathFileAlloc(io, plugin, allocator) catch |err| {
                return diagnostics.path_error("resolve coverage plugin", plugin, err);
            },
            .elf = cwd.realPathFileAlloc(io, kernel, allocator) catch |err| {
                return diagnostics.path_error("resolve kernel ELF", kernel, err);
            },
            .source_root = cwd.realPathFileAlloc(io, "src/kernel", allocator) catch |err| {
                return diagnostics.path_error("resolve kernel source directory", "src/kernel", err);
            },
        };
    } else null;

    if (profile.driver == .hosted and profile.driver.hosted.launch_mode(builtin.os.tag) == null) {
        if (builtin.os.tag == .windows and profile.driver.hosted.os == .linux) {
            std.debug.print("SKIP {s}: Linux hosted kernels require a Linux host\n", .{options.script});
            return;
        }
        return error.UnsupportedHostedTarget;
    }

    const source = cwd.readFileAlloc(io, options.script, allocator, .unlimited) catch |err| {
        return diagnostics.path_error("read script", options.script, err);
    };
    var parser: dsl.Parser = .{ .allocator = allocator, .source = source };
    const statements = parser.parse() catch |err| {
        report(options.script, parser.error_location, err, null, null);
        return error.Reported;
    };

    const artifacts = create_artifacts(io, allocator, options.artifacts_dir) catch |err| {
        return diagnostics.path_error("create a run directory under", options.artifacts_dir, err);
    };
    var dir = cwd.openDir(io, artifacts, .{}) catch |err| {
        return diagnostics.path_error("open run directory", artifacts, err);
    };
    defer dir.close(io);
    std.debug.print("Artifacts: {s}\n", .{artifacts});

    // Keep QEMU's temporary disk overlay and intermediate captures together.
    const scratch = try std.fs.path.join(allocator, &.{ artifacts, ".scratch" });
    dir.createDir(io, ".scratch", .default_dir) catch |err| {
        return diagnostics.path_error("create scratch directory", scratch, err);
    };
    defer dir.deleteTree(io, ".scratch") catch {};
    try init.environ_map.put("TMPDIR", scratch);
    try init.environ_map.put("NOCOLOR", "1");

    switch (profile.driver) {
        .qemu => {
            const report_name = "lcov.info";
            if (coverage) |paths| {
                const output = try std.fs.path.join(allocator, &.{ artifacts, report_name });
                profile = try profile.with_coverage(allocator, paths.plugin, paths.elf, output, paths.source_root);
            }
            run_backend(qemu.Qemu, init, options, profile, statements, dir, scratch) catch |err| {
                if (coverage != null) {
                    std.debug.print("QEMU log: {s}/{s}\n", .{ artifacts, qemu.log_name });
                }
                return err;
            };
            if (coverage != null) {
                const size = if (dir.openFile(io, report_name, .{})) |file| blk: {
                    defer file.close(io);
                    break :blk file.length(io) catch 0;
                } else |_| 0;
                if (size == 0) {
                    std.debug.print("Coverage report missing or empty. See {s}/{s}\n", .{ artifacts, qemu.log_name });
                    return error.Reported;
                }
                std.debug.print("Coverage: {s}/{s}\n", .{ artifacts, report_name });
            }
        },
        .hosted => try run_backend(hosted.Hosted, init, options, profile, statements, dir, scratch),
    }

    std.debug.print("PASS {s}\n", .{options.script});
}

fn run_backend(
    comptime Backend: type,
    init: std.process.Init,
    options: Options,
    profile: config.Config,
    statements: []const dsl.Statement,
    dir: std.Io.Dir,
    scratch: []const u8,
) !void {
    const io = init.io;
    const boot_deadline = std.Io.Clock.awake.now(io).toMilliseconds() +| options.timeouts.boot.milliseconds();
    var backend: Backend = undefined;
    try backend.start(io, init.gpa, init.environ_map, profile, dir, scratch, dsl.uses_lua(statements));
    defer backend.deinit();

    backend.connect(boot_deadline) catch |err| {
        report(options.script, null, err, backend.error_detail, null);
        const log_name = if (Backend == qemu.Qemu) qemu.log_name else "console.log";
        print_log_tail(io, dir, log_name);
        return error.Reported;
    };

    const client: ?rpc.Client = if (backend.take_serial()) |socket|
        .{ .io = io, .allocator = init.gpa, .connection = .{ .socket = socket } }
    else
        null;
    var machine: runner.Runner(Backend) = undefined;
    {
        machine = .{
            .backend = &backend,
            .allocator = init.gpa,
            .timeouts = options.timeouts,
            .output = .{ .io = io, .dir = dir },
            .script_dir = std.fs.path.dirname(options.script) orelse ".",
            .lua_vm = .{ .client = client, .target = profile.target },
        };
        defer machine.lua_vm.deinit();
        machine.run(statements, boot_deadline) catch |err| {
            if (err != error.Reported) {
                const statement = machine.statement;
                const location = if (statement) |current| current.location else null;
                const detail = machine.lua_vm.error_detail() orelse backend.error_detail;
                if (err == error.LuaError and statement != null and statement.?.action == .lua_call) {
                    const loc = statement.?.location;
                    std.debug.print("{s}:{d}:{d}: Lua function '{s}' failed: {s}\n", .{
                        options.script, loc.line, loc.column, statement.?.action.lua_call.name, detail orelse @errorName(err),
                    });
                } else {
                    report(options.script, location, err, detail, machine.console_pattern);
                }
                if (Backend == hosted.Hosted) {
                    print_log_tail(io, dir, "console.log");
                }
            }
            return error.Reported;
        };
    }

    backend.finish() catch |err| {
        report(options.script, null, err, backend.error_detail, null);
        if (Backend == hosted.Hosted) {
            print_log_tail(io, dir, "console.log");
        }
        return error.Reported;
    };

    machine.check_console() catch |err| {
        report(options.script, null, err, null, null);
        return error.Reported;
    };
}

fn print_log_tail(io: std.Io, dir: std.Io.Dir, name: []const u8) void {
    const file = dir.openFile(io, name, .{}) catch return;
    defer file.close(io);

    const size = file.length(io) catch return;
    var buffer: [4096]u8 = undefined;
    const offset = size -| buffer.len;
    const len = file.readPositionalAll(io, &buffer, offset) catch return;
    if (len == 0) {
        return;
    }

    std.debug.print("Guest diagnostics ({s}):\n", .{name});
    var lines = std.mem.tokenizeScalar(u8, buffer[0..len], '\n');
    while (lines.next()) |line| {
        std.debug.print("  {s}\n", .{line});
    }
}

fn create_artifacts(io: std.Io, allocator: std.mem.Allocator, root: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, root);
    const absolute = try cwd.realPathFileAlloc(io, root, allocator);

    while (true) {
        var random: u64 = undefined;
        io.random(std.mem.asBytes(&random));
        const dir = try std.fmt.allocPrint(allocator, "{s}{c}run-{s}", .{
            absolute,
            std.fs.path.sep,
            &std.fmt.hex(random),
        });

        cwd.createDir(io, dir, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(dir);
                continue;
            },
            else => return err,
        };

        return dir;
    }
}

fn report(script: []const u8, location: ?dsl.Location, err: anyerror, detail: ?[]const u8, pattern: ?[]const u8) void {
    if (location) |loc| {
        std.debug.print("{s}:{d}:{d}: {t}", .{ script, loc.line, loc.column, err });
    } else {
        std.debug.print("{s}: {t}", .{ script, err });
    }

    if (pattern) |needle| {
        std.debug.print(" looking for \"{f}\"", .{std.zig.fmtString(needle)});
    }
    if (detail) |message| {
        std.debug.print(" ({s})", .{message});
    }

    std.debug.print("\n", .{});
}
