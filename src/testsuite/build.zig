const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const libgif = b.dependency("libgif", .{}).module("libgif");
    const args = b.dependency("args", .{}).module("args");
    const zqmp = b.dependency("zqmp", .{}).module("zqmp");
    const abi = b.dependency("ashet_abi", .{});
    const rpc = b.dependency("remote_rpc", .{ .target = target });
    const keymaps = keymap_module(b);
    const ashet_abi = abi.module("ashet-abi");
    const machine_id = b.createModule(.{
        .root_source_file = b.path("../kernel/port/machine_id.zig"),
        .imports = &.{.{ .name = "ashet-abi", .module = ashet_abi }},
    });

    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "libgif", .module = libgif },
        .{ .name = "zqmp", .module = zqmp },
        .{ .name = "ashet-abi", .module = ashet_abi },
        .{ .name = "machine-id", .module = machine_id },
        .{ .name = "keymaps", .module = keymaps },
        .{ .name = "remote-rpc-client", .module = rpc.module("remote-rpc-client") },
        .{ .name = "remote-rpc-lua", .module = rpc.module("remote-rpc-lua") },
    };

    const executable = b.addExecutable(.{
        .name = "testsuite",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testsuite.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    executable.root_module.addImport("args", args);
    b.installArtifact(executable);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    b.step("test", "Run testsuite unit tests").dependOn(&b.addRunArtifact(tests).step);

    add_coverage_step(b);

    const generator = b.addExecutable(.{
        .name = "lua-definitions-gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("lua_definitions.zig"),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "abi-parser", .module = abi.module("abi-parser") },
                .{ .name = "rpc-abi", .module = rpc.module("rpc-abi") },
                .{ .name = "wire", .module = rpc.module("wire") },
            },
        }),
    });
    const generate = b.addRunArtifact(generator);
    generate.addFileArg2(abi.namedLazyPath("ashet-abi.json"), .{});
    const definitions = generate.addOutputDirectoryArg2("definitions.lua.d", .{});
    b.addNamedLazyPath("definitions.lua.d", definitions);
}

fn add_coverage_step(b: *std.Build) void {
    const step = b.step("coverage-plugin", "Build the optional QEMU RV32 coverage plugin");
    if (b.graph.host.result.os.tag != .linux) {
        step.dependOn(&b.addFail("The coverage plugin requires a Linux host").step);
        return;
    }

    const include_dir = b.option([]const u8, "qemu-plugin-include", "Directory containing the host QEMU's qemu-plugin.h") orelse "/usr/include";
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("coverage/bindings.h"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    bindings.addIncludePath(.{ .cwd_relative = include_dir });
    bindings.linkSystemLibrary("libdw", .{ .use_pkg_config = .force });
    bindings.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .force });

    const plugin = b.addLibrary(.{
        .name = "ashet-coverage",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("coverage/coverage.zig"),
            .target = b.graph.host,
            .optimize = .safe,
            .imports = &.{.{ .name = "coverage-bindings", .module = bindings.createModule() }},
        }),
    });
    step.dependOn(&b.addInstallArtifact(plugin, .{}).step);
}

// Embed the same layouts the guest uses so text translation tracks layout changes.
fn keymap_module(b: *std.Build) *std.Build.Module {
    const keymaps = b.createModule(.{
        .root_source_file = b.path("keymaps.zig"),
    });

    keymaps.addAnonymousImport("layout-de", .{ .root_source_file = b.path("../kernel/data/keyboard/layouts/de") });
    keymaps.addAnonymousImport("layout-pl", .{ .root_source_file = b.path("../kernel/data/keyboard/layouts/pl") });

    return keymaps;
}
