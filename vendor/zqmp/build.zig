const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Run generator and QMP protocol tests");

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const qemu = b.dependency("qemu", .{});

    const codec = b.createModule(.{
        .root_source_file = b.path("src/codec.zig"),
    });

    const generator_module = b.createModule(.{
        .root_source_file = b.path("src/generate.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const generator = b.addExecutable(.{
        .name = "zqmp-generate",
        .root_module = generator_module,
    });

    const qapi_mod = blk: {
        const generate = b.addRunArtifact(generator);
        generate.addDirectoryArg2(qemu.path("qapi"), .{ .make_absolute = true });

        const source = generate.addOutputFileArg2("qapi.zig", .{ .make_absolute = true });
        b.getInstallStep().dependOn(&generate.step);

        break :blk b.createModule(.{
            .root_source_file = source,
            .imports = &.{.{ .name = "codec", .module = codec }},
        });
    };

    const zqmp = b.addModule("zqmp", .{
        .root_source_file = b.path("src/zqmp.zig"),
        .imports = &.{
            .{ .name = "codec", .module = codec },
            .{ .name = "qapi", .module = qapi_mod },
        },
    });

    // Unit Tests:

    const generator_tests = b.addTest(.{
        .root_module = generator_module,
    });
    test_step.dependOn(&b.addRunArtifact(generator_tests).step);

    const library_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zqmp", .module = zqmp }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(library_tests).step);
}
