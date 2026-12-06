const std = @import("std");
const Dir = std.Io.Dir;
const path = Dir.path;
const Lines = std.mem.SplitIterator(u8, .scalar);
const EditedFiles = std.StringArrayHashMapUnmanaged([]const u8);
const whitespace = &std.ascii.whitespace;

const PatchLocation = struct {
    target: []const u8 = "",
    section: usize = 0,
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const cwd: Dir = .cwd();

    var output_path: []const u8 = "";
    var source_path: []const u8 = "";
    var patches: std.ArrayList([]const u8) = .empty;
    for (argv[1..]) |arg| {
        if (std.mem.cutPrefix(u8, arg, "--output=")) |value| {
            output_path = value;
        } else if (std.mem.cutPrefix(u8, arg, "--source=")) |value| {
            source_path = value;
        } else if (std.mem.cutPrefix(u8, arg, "--patch=")) |value| {
            try patches.append(arena, value);
        } else {
            std.log.err("Unknown argument {s}", .{arg});
            return 1;
        }
    }
    if (source_path.len == 0 or output_path.len == 0) {
        std.debug.print("usage: create-derivation --source=<dir> --output=<dir> [--patch=<file> ...]\n", .{});
        return 1;
    }

    const source = try cwd.openDir(io, source_path, .{ .iterate = true });
    defer source.close(io);
    var source_buffer: [Dir.max_path_bytes]u8 = undefined;
    const source_absolute = source_buffer[0..try source.realPath(io, &source_buffer)];

    var cwd_buffer: [Dir.max_path_bytes]u8 = undefined;
    const cwd_absolute = cwd_buffer[0..try cwd.realPath(io, &cwd_buffer)];
    const output_absolute = try path.resolveAlloc(arena, &.{ cwd_absolute, output_path });
    if (pathsOverlap(source_absolute, output_absolute)) return error.SourceAndOutputOverlap;

    var edited: EditedFiles = .empty;
    for (patches.items) |patch_path| {
        var location: PatchLocation = .{};
        stagePatch(io, arena, source, &edited, patch_path, &location) catch |err| {
            if (location.section != 0) {
                std.log.err("{s} ({s}, section {d}): {t}", .{ patch_path, location.target, location.section, err });
            } else if (location.target.len != 0) {
                std.log.err("{s} ({s}): {t}", .{ patch_path, location.target, err });
            } else {
                std.log.err("{s}: {t}", .{ patch_path, err });
            }
            return 1;
        };
    }

    const output = try cwd.createDirPathOpen(io, output_path, .{ .open_options = .{ .follow_symlinks = false } });
    defer output.close(io);
    var output_buffer: [Dir.max_path_bytes]u8 = undefined;
    const output_real = output_buffer[0..try output.realPath(io, &output_buffer)];
    if (pathsOverlap(source_absolute, output_real)) return error.SourceAndOutputOverlap;

    try linkTree(io, init.gpa, source, source_absolute, output);
    for (edited.keys(), edited.values()) |target, body| try writePatch(io, output, target, body);
    return 0;
}

fn stagePatch(
    io: std.Io,
    allocator: std.mem.Allocator,
    source: Dir,
    edited: *EditedFiles,
    patch_path: []const u8,
    location: *PatchLocation,
) !void {
    const patch = try Dir.cwd().readFileAlloc(io, patch_path, allocator, .limited(1 << 25));
    var lines = std.mem.splitScalar(u8, patch, '\n');
    const header = lines.first();
    if (std.mem.cutPrefix(u8, header, "// @create ")) |raw_target| {
        const target = std.mem.trim(u8, raw_target, whitespace);
        location.target = target;
        try validateTarget(target);
        for (edited.keys()) |existing| {
            if (pathsOverlap(existing, target)) return error.CreateTargetExists;
        }
        if (source.statFile(io, target, .{ .follow_symlinks = false })) |_| {
            return error.CreateTargetExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try edited.put(allocator, target, lines.rest());
        return;
    }

    const raw_target = std.mem.cutPrefix(u8, header, "// @file ") orelse return error.InvalidPatchHeader;
    const target = std.mem.trim(u8, raw_target, whitespace);
    location.target = target;
    try validateTarget(target);
    var body = edited.get(target) orelse blk: {
        const status = source.statFile(io, target, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.EditTargetNotFound,
            else => return err,
        };
        if (status.kind != .file) return error.EditTargetIsNotFile;
        break :blk try source.readFileAlloc(io, target, allocator, .unlimited);
    };

    while (lines.next()) |line| {
        const directive = std.mem.trim(u8, line, whitespace);
        if (directive.len == 0) continue;
        location.section += 1;
        if (!std.mem.eql(u8, directive, "// @match")) return error.ExpectedMatchDirective;
        const pattern = try takeSectionBody(&lines, "// @replace", error.ExpectedReplaceDirective);
        const replacement = try takeSectionBody(&lines, "// @end", error.ExpectedEndDirective);
        body = try replaceSection(allocator, body, pattern, replacement);
    }
    if (location.section == 0) return error.MissingSections;
    try edited.put(allocator, target, body);
}

fn validateTarget(target: []const u8) error{InvalidPatchTarget}!void {
    if (std.mem.indexOfAny(u8, target, " \t\r\n\\:\x00") != null) return error.InvalidPatchTarget;

    var components = std.mem.splitScalar(u8, target, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) {
            return error.InvalidPatchTarget;
        }
    }
}

fn takeSectionBody(lines: *Lines, end_directive: []const u8, missing: anyerror) ![]const u8 {
    const body = lines.rest();
    while (lines.rest().len != 0) {
        const offset = body.len - lines.rest().len;
        const directive = std.mem.trim(u8, lines.next().?, whitespace);
        if (std.mem.eql(u8, directive, end_directive)) return body[0..offset];
        if (std.mem.eql(u8, directive, "// @match") or
            std.mem.eql(u8, directive, "// @replace") or
            std.mem.eql(u8, directive, "// @end")) return missing;
    }
    return missing;
}

fn replaceSection(
    allocator: std.mem.Allocator,
    body: []const u8,
    raw_pattern: []const u8,
    replacement: []const u8,
) ![]const u8 {
    const pattern = std.mem.trim(u8, raw_pattern, whitespace);
    if (pattern.len == 0) return error.EmptyMatch;

    const Span = struct { start: usize, end: usize };
    var match: ?Span = null;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.rest().len != 0) : (_ = lines.next()) {
        if (matchTail(lines, pattern)) |tail| {
            if (match != null) return error.AmbiguousMatch;
            match = .{ .start = body.len - lines.rest().len, .end = body.len - tail.len };
        }
    }
    const span = match orelse return error.MatchNotFound;
    return std.mem.concat(allocator, u8, &.{ body[0..span.start], replacement, body[span.end..] });
}

fn matchTail(start: Lines, pattern: []const u8) ?[]const u8 {
    var candidate = start;
    var expected = std.mem.splitScalar(u8, pattern, '\n');
    var first = true;
    while (expected.next()) |line| {
        const wanted = std.mem.cutSuffix(u8, line, "\r") orelse line;
        const raw = candidate.next() orelse return null;
        var actual = std.mem.cutSuffix(u8, raw, "\r") orelse raw;
        if (first) actual = std.mem.trimStart(u8, actual, whitespace);
        if (expected.rest().len == 0) actual = std.mem.trimEnd(u8, actual, whitespace);
        if (!std.mem.eql(u8, actual, wanted)) return null;
        first = false;
    }
    return candidate.rest();
}

fn pathsOverlap(first: []const u8, second: []const u8) bool {
    const short, const long = if (first.len <= second.len) .{ first, second } else .{ second, first };
    if (!std.mem.startsWith(u8, long, short)) return false;
    return long.len == short.len or path.isSep(short[short.len - 1]) or path.isSep(long[short.len]);
}

fn linkTree(io: std.Io, allocator: std.mem.Allocator, source: Dir, source_path: []const u8, output: Dir) !void {
    var entries = source.iterate();
    while (try entries.next(io)) |entry| {
        const absolute = try path.join(allocator, &.{ source_path, entry.name });
        defer allocator.free(absolute);
        switch (entry.kind) {
            .directory => {
                const source_child = try source.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer source_child.close(io);
                const output_child = try openOutputDir(io, output, entry.name);
                defer output_child.close(io);
                try linkTree(io, allocator, source_child, absolute, output_child);
            },
            .file => try output.symLinkAtomic(io, absolute, entry.name, .{}),
            .sym_link => {
                const status = try source.statFile(io, entry.name, .{});
                try output.symLinkAtomic(io, absolute, entry.name, .{ .is_directory = status.kind == .directory });
            },
            else => return error.UnsupportedSourceEntry,
        }
    }
}

fn openOutputDir(io: std.Io, output: Dir, name: []const u8) !Dir {
    output.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return output.openDir(io, name, .{ .follow_symlinks = false });
}

fn writePatch(io: std.Io, output: Dir, target: []const u8, body: []const u8) !void {
    if (std.mem.indexOfScalar(u8, target, '/')) |separator| {
        const child = try openOutputDir(io, output, target[0..separator]);
        defer child.close(io);
        return writePatch(io, child, target[separator + 1 ..], body);
    }
    // Replace the directory entry so an existing symlink is never opened for writing.
    var file = try output.createFileAtomic(io, target, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, body);
    try file.replace(io);
}
