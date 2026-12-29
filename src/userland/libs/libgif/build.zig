const std = @import("std");

pub fn build(b: *std.Build) void {
    const abi = b.dependency("abi", .{}).module("ashet-abi");
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/gif.zig"),
        .imports = &.{.{ .name = "ashet-abi", .module = abi }},
    };
    _ = b.addModule("libgif", options);

    var test_options = options;
    test_options.target = b.standardTargetOptions(.{});
    test_options.optimize = b.standardOptimizeOption(.{});
    const tests = b.addTest(.{ .root_module = b.createModule(test_options) });
    b.step("test", "Run GIF codec tests").dependOn(&b.addRunArtifact(tests).step);
}
