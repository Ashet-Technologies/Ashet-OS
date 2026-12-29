//! Collects RV32 kernel instruction hits and publishes line coverage as LCOV.

const std = @import("std");
const c = @import("coverage-bindings");

const gpa = std.heap.c_allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const Hit = std.atomic.Value(bool);

export var qemu_plugin_version: c_int = c.QEMU_PLUGIN_VERSION;

const Argument = enum { elf, out, source_root };

const Segment = struct {
    start: u64,
    end: u64,
    // Compressed RV32 instructions can start at any halfword in the segment.
    hits: []Hit,

    fn slot(self: Segment, address: u64) usize {
        return @intCast((address - self.start + 1) / 2);
    }
};

const Line_Range = struct {
    path: []const u8,
    number: c_int,
    hits: []const Hit,

    fn less_than(_: void, a: Line_Range, b: Line_Range) bool {
        return switch (std.mem.order(u8, a.path, b.path)) {
            .lt => true,
            .eq => a.number < b.number,
            .gt => false,
        };
    }

    fn reached(self: Line_Range) bool {
        for (self.hits) |*hit| {
            if (hit.load(.monotonic)) {
                return true;
            }
        }
        return false;
    }
};

const Coverage = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    source_root: []const u8,
    output: []const u8,
    segments: []Segment = &.{},
    lines: std.ArrayList(Line_Range) = .empty,

    fn destroy(self: *Coverage) void {
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn load(self: *Coverage, path: []const u8) !void {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        self.segments = try read_segments(file, self.arena.allocator());

        const dwarf = c.dwarf_begin(file.handle, c.DWARF_C_READ) orelse {
            std.debug.print("ashet-coverage: {s}\n", .{c.dwarf_errmsg(-1)});
            return error.MissingDwarf;
        };
        defer _ = c.dwarf_end(dwarf);
        try self.read_lines(dwarf);
    }

    fn read_lines(self: *Coverage, dwarf: *c.Dwarf) !void {
        var paths: std.StringHashMapUnmanaged(?[]const u8) = .empty;
        var offset: c.Dwarf_Off = 0;
        var unit: ?*c.Dwarf_CU = null;

        while (true) {
            var files: ?*c.Dwarf_Files = null;
            var lines: ?*c.Dwarf_Lines = null;
            var count: usize = 0;
            switch (c.dwarf_next_lines(dwarf, offset, &offset, &unit, &files, null, &lines, &count)) {
                0 => {},
                1 => break,
                else => return error.InvalidDwarfLineTable,
            }
            var dirs: [*c]const [*c]const u8 = null;
            var dir_count: usize = 0;
            if (c.dwarf_getsrcdirs(files, &dirs, &dir_count) != 0) {
                return error.InvalidDwarfSourceDirectories;
            }
            const comp_dir = if (dir_count != 0 and dirs[0] != null) std.mem.span(dirs[0]) else ".";
            try self.read_line_table(&paths, lines.?, count, comp_dir);
        }

        if (self.lines.items.len == 0) {
            return error.NoExecutableDwarfLines;
        }
        std.mem.sort(Line_Range, self.lines.items, {}, Line_Range.less_than);
    }

    fn read_line_table(self: *Coverage, paths: *std.StringHashMapUnmanaged(?[]const u8), table: *c.Dwarf_Lines, count: usize, comp_dir: []const u8) !void {
        const allocator = self.arena.allocator();
        for (0..(count -| 1)) |i| {
            const row = c.dwarf_onesrcline(table, i);
            const next = c.dwarf_onesrcline(table, i + 1);
            var start: c.Dwarf_Addr = undefined;
            var end: c.Dwarf_Addr = undefined;
            var number: c_int = undefined;
            var end_sequence: bool = undefined;
            if (c.dwarf_lineendsequence(row, &end_sequence) != 0 or
                c.dwarf_lineaddr(row, &start) != 0 or c.dwarf_lineaddr(next, &end) != 0 or
                c.dwarf_lineno(row, &number) != 0)
            {
                return error.InvalidDwarfLineRow;
            }
            // An end-sequence row bounds the last line but does not describe code.
            if (end_sequence or number <= 0 or start >= end) {
                continue;
            }
            const name = c.dwarf_linesrc(row, null, null) orelse continue;
            const path = (try self.source_path(paths, std.mem.span(name), comp_dir)) orelse continue;

            for (self.segments) |segment| {
                const first = @max(start, segment.start);
                const last = @min(end, segment.end);
                if (first >= last) {
                    continue;
                }
                const hits = segment.hits[segment.slot(first)..segment.slot(last)];
                if (hits.len != 0) {
                    try self.lines.append(allocator, .{ .path = path, .number = number, .hits = hits });
                }
            }
        }
    }

    fn source_path(self: *Coverage, paths: *std.StringHashMapUnmanaged(?[]const u8), name: []const u8, comp_dir: []const u8) !?[]const u8 {
        const allocator = self.arena.allocator();
        const absolute = std.fs.path.isAbsolute(name);
        const path = if (absolute) name else try std.fs.path.join(gpa, &.{ comp_dir, name });
        defer if (!absolute) gpa.free(path);

        if (paths.get(path)) |cached| {
            return cached;
        }

        const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        const accepted = if (resolved) |full| blk: {
            const in_root = std.mem.startsWith(u8, full, self.source_root) and
                (self.source_root.len == 1 or (full.len > self.source_root.len and full[self.source_root.len] == '/'));
            break :blk if (in_root and std.mem.indexOfAny(u8, full, "\r\n") == null) full else null;
        } else null;
        try paths.put(allocator, try allocator.dupe(u8, path), accepted);
        return accepted;
    }

    fn write_report(self: *Coverage) !void {
        var file = try std.Io.Dir.cwd().createFileAtomic(io, self.output, .{ .replace = true });
        defer file.deinit(io);
        var buffer: [8192]u8 = undefined;
        var writer = file.file.writer(io, &buffer);
        const out = &writer.interface;
        try out.writeAll("TN:\n");

        var lines = self.lines.items;
        while (lines.len != 0) {
            const path = lines[0].path;
            try out.print("SF:{s}\n", .{path});
            var found: usize = 0;
            var hit: usize = 0;
            while (lines.len != 0 and std.mem.eql(u8, lines[0].path, path)) {
                const number = lines[0].number;
                var reached = false;
                while (lines.len != 0 and lines[0].number == number and std.mem.eql(u8, lines[0].path, path)) {
                    reached = reached or lines[0].reached();
                    lines = lines[1..];
                }
                try out.print("DA:{d},{d}\n", .{ number, @intFromBool(reached) });
                found += 1;
                hit += @intFromBool(reached);
            }
            try out.print("LF:{d}\nLH:{d}\nend_of_record\n", .{ found, hit });
        }
        try out.flush();
        try file.replace(io);
    }
};

fn read_segments(file: std.Io.File, allocator: std.mem.Allocator) ![]Segment {
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const header = try std.elf.Header.read(&reader.interface);
    if (header.is_64 or header.machine != .RISCV or header.type != .EXEC or header.endian != .little) {
        return error.ExpectedFixedAddressRv32Elf;
    }
    if (header.phentsize != @sizeOf(std.elf.Elf32.Phdr)) {
        return error.InvalidProgramHeaderSize;
    }

    const file_size = try file.length(io);
    var segments: std.ArrayList(Segment) = .empty;
    var headers = header.iterateProgramHeaders(&reader);
    while (try headers.next()) |program| {
        if (program.type != .LOAD or !program.flags.X or program.filesz == 0) {
            continue;
        }
        const start = std.mem.alignForward(u64, program.vaddr, 2);
        const end = program.vaddr + program.filesz;
        if (end > @as(u64, std.math.maxInt(u32)) + 1 or program.filesz > program.memsz or
            program.offset + program.filesz > file_size)
        {
            return error.InvalidExecutableSegment;
        }
        if (start >= end) {
            continue;
        }

        const hits = try allocator.alloc(Hit, @intCast((end - start + 1) / 2));
        @memset(hits, Hit.init(false));
        try segments.append(allocator, .{ .start = start, .end = end, .hits = hits });
    }
    if (segments.items.len == 0) {
        return error.NoExecutableSegments;
    }
    return segments.toOwnedSlice(allocator);
}

fn instruction_reached(_: c_uint, data: ?*anyopaque) callconv(.c) void {
    const hit: *Hit = @ptrCast(@alignCast(data.?));
    hit.store(true, .monotonic);
}

fn translate_block(block: ?*c.qemu_plugin_tb, data: ?*anyopaque) callconv(.c) void {
    const coverage: *const Coverage = @ptrCast(@alignCast(data.?));
    for (0..c.qemu_plugin_tb_n_insns(block)) |i| {
        const insn = c.qemu_plugin_tb_get_insn(block, i);
        const pc = c.qemu_plugin_insn_vaddr(insn);
        if (pc % 2 != 0) {
            continue;
        }
        for (coverage.segments) |segment| {
            if (pc >= segment.start and pc < segment.end) {
                c.qemu_plugin_register_vcpu_insn_exec_cb(insn, instruction_reached, c.QEMU_PLUGIN_CB_NO_REGS, &segment.hits[segment.slot(pc)]);
            }
        }
    }
}

fn finish(data: ?*anyopaque) callconv(.c) void {
    const coverage: *Coverage = @ptrCast(@alignCast(data.?));
    defer coverage.destroy();
    coverage.write_report() catch |err| {
        std.debug.print("ashet-coverage: cannot publish report {s}: {t}\n", .{ coverage.output, err });
    };
}

/// Installs instruction coverage for a fixed-address RV32 system image.
export fn qemu_plugin_install(id: c.qemu_plugin_id_t, info: *const c.qemu_info_t, argc: c_int, argv: [*]const [*:0]const u8) c_int {
    if (!info.system_emulation or !std.mem.eql(u8, std.mem.span(info.target_name), "riscv32")) {
        std.debug.print("ashet-coverage: RV32 system emulation is required\n", .{});
        return -1;
    }
    const coverage = load_coverage(argv[0..@intCast(argc)]) catch |err| {
        if (err != error.Reported) {
            std.debug.print("ashet-coverage: {t}\n", .{err});
        }
        return -1;
    };
    c.qemu_plugin_register_vcpu_tb_trans_cb(id, translate_block, coverage);
    c.qemu_plugin_register_atexit_cb(id, finish, coverage);
    return 0;
}

fn load_coverage(argv: []const [*:0]const u8) !*Coverage {
    var args: std.EnumArray(Argument, ?[]const u8) = .initFill(null);
    for (argv) |arg| {
        var pair = std.mem.splitScalar(u8, std.mem.span(arg), '=');
        const key = std.meta.stringToEnum(Argument, pair.first());
        const value = pair.rest();
        if (key == null or value.len == 0 or args.get(key.?) != null) {
            std.debug.print("ashet-coverage: unknown, empty, or duplicate argument: {s}\n", .{arg});
            return error.Reported;
        }
        args.set(key.?, value);
    }
    for (std.enums.values(Argument)) |key| {
        if (args.get(key) == null) {
            std.debug.print("ashet-coverage: missing {t}= argument\n", .{key});
            return error.Reported;
        }
    }

    const coverage = try gpa.create(Coverage);
    coverage.* = .{ .source_root = undefined, .output = undefined };
    errdefer coverage.destroy();
    const allocator = coverage.arena.allocator();
    coverage.output = try allocator.dupe(u8, args.get(.out).?);
    const cwd = std.Io.Dir.cwd();
    const source_root = args.get(.source_root).?;
    const dir = cwd.openDir(io, source_root, .{}) catch |err| {
        std.debug.print("ashet-coverage: cannot open source_root {s}: {t}\n", .{ source_root, err });
        return error.Reported;
    };
    defer dir.close(io);
    coverage.source_root = try cwd.realPathFileAlloc(io, source_root, allocator);

    const elf = args.get(.elf).?;
    coverage.load(elf) catch |err| {
        std.debug.print("ashet-coverage: cannot load {s} for {s}: {t}\n", .{ elf, coverage.source_root, err });
        return error.Reported;
    };
    return coverage;
}
