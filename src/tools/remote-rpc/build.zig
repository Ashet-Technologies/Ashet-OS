const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const abi_dep = b.dependency("abi", .{});

    const abi_mod = abi_dep.module("ashet-abi");
    const abi_parser_mod = abi_dep.module("abi-parser");

    const abi_json_path = abi_dep.namedLazyPath("ashet-abi.json");

    const wire = b.addModule("wire", .{
        .root_source_file = b.path("src/wire.zig"),
    });

    const generator = b.addExecutable(.{
        .name = "remote-rpc-gen",
        .root_module = b.createModule(.{
            .target = b.graph.host,
            .root_source_file = b.path("src/generate.zig"),
            .imports = &.{
                .{ .name = "abi-parser", .module = abi_parser_mod },
                .{ .name = "wire", .module = wire },
            },
        }),
    });
    const wire_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/wire.zig"),
        .target = b.graph.host,
    }) });
    b.step("test", "Run RPC wire tests").dependOn(&b.addRunArtifact(wire_tests).step);

    const generate = b.addRunArtifact(generator);
    generate.addFileArg(abi_json_path);
    const generated = generate.addOutputFileArg("rpc-abi.zig");

    const bindings = b.addModule("rpc-abi", .{
        .root_source_file = generated,
        .imports = &.{
            .{ .name = "abi", .module = abi_mod },
            .{ .name = "wire", .module = wire },
        },
    });

    const serial = b.dependency("serial", .{});
    const client = b.addModule("remote-rpc-client", .{
        .root_source_file = b.path("src/client.zig"),
        .imports = &.{
            .{ .name = "rpc-abi", .module = bindings },
            .{ .name = "wire", .module = wire },
            .{ .name = "serial", .module = serial.module("serial") },
        },
    });

    const lua_dep = b.dependencyLazy("lua", .{ .target = target }) catch return;
    const lua_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/lua_api.h"),
        .target = target,
        .optimize = .debug,
    });
    lua_headers.addIncludePath(lua_dep.namedLazyPath("headers"));

    const lua_api = lua_headers.createModule();
    const lua_bindings = b.addModule("remote-rpc-lua", .{
        .root_source_file = b.path("src/lua_rpc.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "client", .module = client },
            .{ .name = "lua", .module = lua_api },
        },
    });
    lua_bindings.linkLibrary(lua_dep.artifact("lua"));

    const executable = b.addExecutable(.{
        .name = "ashet-remote-rpc",
        .root_module = b.createModule(.{
            .target = target,
            .root_source_file = b.path("src/main.zig"),
            .imports = &.{
                .{ .name = "client", .module = client },
                .{ .name = "lua", .module = lua_api },
                .{ .name = "rpc-lua", .module = lua_bindings },
            },
        }),
    });
    b.installArtifact(executable);
}
