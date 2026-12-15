const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const shared = b.option(bool, "shared", "Build the shared Lua library") orelse target.result.isMinGW();
    const use_readline = b.option(bool, "use_readline", "Enable readline in the Lua interpreter") orelse false;
    const source = b.dependency("lua", .{}).path("src");
    b.addNamedLazyPath("headers", source);

    const library = add_library(b, source, target, optimize, .static);
    b.installArtifact(library);

    const interpreter = b.addExecutable(.{
        .name = "lua_exe",
        .root_module = create_module(b, source, target, optimize),
    });
    interpreter.root_module.addCSourceFile(.{ .file = source.path(b, "lua.c"), .flags = &cflags });
    if (use_readline) {
        interpreter.root_module.addCMacro("LUA_USE_READLINE", "1");
        interpreter.root_module.linkSystemLibrary("readline", .{});
    }
    if (shared) {
        const shared_library = add_library(b, source, target, optimize, .dynamic);
        b.installArtifact(shared_library);
        interpreter.root_module.linkLibrary(shared_library);
    } else {
        interpreter.root_module.linkLibrary(library);
    }
    b.installArtifact(interpreter);

    const compiler = b.addExecutable(.{
        .name = "luac",
        .root_module = create_module(b, source, target, optimize),
    });
    compiler.root_module.addCSourceFile(.{ .file = source.path(b, "luac.c"), .flags = &cflags });
    compiler.root_module.linkLibrary(library);
    b.installArtifact(compiler);

    const run = b.addRunArtifact(interpreter);
    run.addPassthruArgs();
    b.step("run", "Run the Lua interpreter").dependOn(&run.step);
}

fn create_module(
    b: *std.Build,
    source: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    module.addIncludePath(source);
    if (!target.result.isMinGW()) {
        module.linkSystemLibrary("m", .{});
    }

    switch (target.result.os.tag) {
        .linux, .freebsd, .netbsd, .openbsd => {
            module.addCMacro("LUA_USE_LINUX", "1");
            module.linkSystemLibrary("dl", .{});
        },
        .macos => module.addCMacro("LUA_USE_MACOSX", "1"),
        .ios => module.addCMacro("LUA_USE_IOS", "1"),
        .illumos => {
            module.addCMacro("LUA_USE_POSIX", "1");
            module.addCMacro("LUA_USE_DLOPEN", "1");
            module.linkSystemLibrary("dl", .{});
        },
        else => {},
    }
    return module;
}

fn add_library(
    b: *std.Build,
    source: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    linkage: std.builtin.LinkMode,
) *std.Build.Step.Compile {
    const module = create_module(b, source, target, optimize);
    const windows_dll = linkage == .dynamic and target.result.os.tag == .windows;
    if (windows_dll) {
        module.addCMacro("LUA_BUILD_AS_DLL", "1");
    }
    module.addCSourceFiles(.{ .root = source, .files = &base_src, .flags = &cflags });
    const library = b.addLibrary(.{
        .name = if (windows_dll) "lua54" else "lua",
        .root_module = module,
        .linkage = linkage,
    });
    library.installHeadersDirectory(source, "", .{ .include_extensions = &lua_headers });
    return library;
}

const cflags = [_][]const u8{
    "-std=gnu99",
    "-Wall",
    "-Wextra",
};

const core_src = [_][]const u8{
    "lapi.c",
    "lcode.c",
    "lctype.c",
    "ldebug.c",
    "ldo.c",
    "ldump.c",
    "lfunc.c",
    "lgc.c",
    "llex.c",
    "lmem.c",
    "lobject.c",
    "lopcodes.c",
    "lparser.c",
    "lstate.c",
    "lstring.c",
    "ltable.c",
    "ltm.c",
    "lundump.c",
    "lvm.c",
    "lzio.c",
};
const lib_src = [_][]const u8{
    "lauxlib.c",
    "lbaselib.c",
    "lcorolib.c",
    "ldblib.c",
    "liolib.c",
    "lmathlib.c",
    "loadlib.c",
    "loslib.c",
    "lstrlib.c",
    "ltablib.c",
    "lutf8lib.c",
    "linit.c",
};
const base_src = core_src ++ lib_src;

const lua_headers = [_][]const u8{
    "lua.h",
    "luaconf.h",
    "lualib.h",
    "lauxlib.h",
    "lua.hpp",
};
