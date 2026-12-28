const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const args = b.dependency("args", .{}).module("args");
    const zqmp = b.dependency("zqmp", .{}).module("zqmp");
    const abi = b.dependency("ashet_abi", .{});
    const rpc = b.dependency("remote_rpc", .{ .target = target });
    const keymaps = keymap_module(b);

    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "zqmp", .module = zqmp },
        .{ .name = "ashet-abi", .module = abi.module("ashet-abi") },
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

// Embed the same layouts the guest uses so text translation tracks layout changes.
fn keymap_module(b: *std.Build) *std.Build.Module {
    const keymaps = b.createModule(.{
        .root_source_file = b.path("keymaps.zig"),
    });

    keymaps.addAnonymousImport("layout-de", .{ .root_source_file = b.path("../kernel/data/keyboard/layouts/de") });
    keymaps.addAnonymousImport("layout-pl", .{ .root_source_file = b.path("../kernel/data/keyboard/layouts/pl") });

    return keymaps;
}
