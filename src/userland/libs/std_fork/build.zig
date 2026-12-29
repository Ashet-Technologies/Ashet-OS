const std = @import("std");

const patches = [_][]const u8{
    "patches/0000-compiler_rt-panic.zpatch",
    "patches/0001-panic.zpatch",
    "patches/0002-start.zpatch",
    "patches/0003-os.zpatch",
    "patches/0004-ashet.zpatch",
    "patches/0005-log.zpatch",
    "patches/0006-Io.zpatch",
    "patches/0007-calling-convention.zpatch",
    "patches/0008-compiler-rt-guard.zpatch",
    "patches/0009-enums.zpatch",
};

pub fn build(b: *std.Build) void {
    const tool = b.addExecutable(.{
        .name = "create-derivation",
        .root_module = b.createModule(.{
            .root_source_file = b.path("create-derivation.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });

    const run = b.addRunArtifact(tool);
    run.addDirectoryArg2(b.graph.path(.zig_lib, ""), .{ .prefix = "--source=", .make_absolute = true });
    for (patches) |patch| {
        run.addFileArg2(b.path(patch), .{ .prefix = "--patch=", .make_absolute = true });
    }

    const lib = run.addOutputDirectoryArg2("lib", .{ .prefix = "--output=" });

    // Provide the new "lib" path to package consumers
    b.addNamedLazyPath("lib", lib);

    // And install the directory so we can install it into a prefix:
    b.installDirectory(.{
        .source_dir = lib,
        .install_dir = .lib,
        .install_subdir = "",
    });
}
