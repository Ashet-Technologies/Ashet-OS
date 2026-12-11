const std = @import("std");
const AshetOS = @import("AshetOS");

pub fn build(b: *std.Build) void {
    const target = AshetOS.standardTargetOption(b);
    const optimize = b.standardOptimizeOption(.{});
    const sdk = AshetOS.init(b, "AshetOS", .{ .target = target });
    const rpc = b.dependency("rpc", .{});

    const app = sdk.addApp(.{
        .name = "remote-rpc",
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("main.zig"),
    });
    app.exe.root_module.addImport("wire", rpc.module("wire"));
    app.exe.root_module.addImport("rpc-abi", rpc.module("rpc-abi"));
    sdk.installApp(app, .{});
}
