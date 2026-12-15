const std = @import("std");
const rpc = @import("client");
const lua_cli = @import("lua_cli.zig");

const Call = rpc.abi.Call;
const Timer = rpc.abi.ARC.clock_Timer;

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);

    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try std.Io.File.stdout().writeStreamingAll(init.io,
            \\Usage: ashet-remote-rpc [--timeout-ms N] {--unix PATH | --serial DEVICE} [COMMAND]
            \\
            \\With no command, start an interactive Lua session.
            \\  run FILE [ARGS...]      Run a Lua script. Use - for stdin.
            \\  -e CHUNK               Evaluate a Lua chunk.
            \\  smoke                  Exercise the RPC connection.
            \\  dump ADDRESS SIZE FILE Stream target memory to FILE.
            \\
        );
        return 0;
    }

    var pos: usize = 1;
    var timeout_ms: i64 = 30_000;
    if (args.len > 2 and std.mem.eql(u8, args[pos], "--timeout-ms")) {
        timeout_ms = try std.fmt.parseInt(i64, args[pos + 1], 10);
        if (timeout_ms <= 0)
            return error.InvalidTimeout;
        pos += 2;
    }
    if (args.len - pos < 2)
        return error.ExpectedConnection;

    const mode = args[pos];
    const command_args = args[pos + 2 ..];
    const command = try parse_command(command_args);
    const connection: rpc.Connection = if (std.mem.eql(u8, mode, "--unix"))
        try .connect_unix(init.io, args[pos + 1])
    else if (std.mem.eql(u8, mode, "--serial"))
        try .open_serial(init.io, args[pos + 1])
    else
        return error.ExpectedUnixOrSerial;

    var client: rpc.Client = .{
        .io = init.io,
        .connection = connection,
        .allocator = init.gpa,
        .progress_timeout_ms = timeout_ms,
    };
    defer client.deinit();

    switch (command) {
        .lua => |lua_mode| return lua_cli.run(&client, lua_mode),
        .smoke => {
            try smoke(&client);
            try std.Io.File.stdout().writeStreamingAll(init.io, "remote-rpc smoke passed\n");
        },
        .dump => {
            const address = try std.fmt.parseInt(u32, command_args[1], 0);
            const size = try std.fmt.parseInt(u32, command_args[2], 0);
            var output = try std.Io.Dir.cwd().createFileAtomic(init.io, command_args[3], .{});
            defer output.deinit(init.io);
            var buffer: [8192]u8 = undefined;
            var writer = output.file.writer(init.io, &buffer);
            try check_status(try client.read(address, size, &writer.interface), .success);
            try writer.interface.flush();
            try output.link(init.io);
        },
    }
    return 0;
}

const Command = union(enum) { lua: lua_cli.Mode, smoke, dump };

fn parse_command(args: []const [:0]const u8) !Command {
    if (args.len == 0)
        return .{ .lua = .interactive };

    const command = args[0];
    if (std.mem.eql(u8, command, "run")) {
        if (args.len < 2)
            return error.ExpectedScript;
        return .{ .lua = .{ .script = args[1..] } };
    }
    if (std.mem.eql(u8, command, "-e")) {
        if (args.len != 2)
            return error.ExpectedLuaChunk;
        return .{ .lua = .{ .expression = args[1] } };
    }
    if (std.mem.eql(u8, command, "smoke")) {
        if (args.len != 1)
            return error.UnexpectedArgument;
        return .smoke;
    }
    if (std.mem.eql(u8, command, "dump")) {
        if (args.len != 4)
            return error.ExpectedAddressSizeAndOutput;
        return .dump;
    }
    return error.UnknownCommand;
}

fn smoke(client: *rpc.Client) !void {
    _ = try checked(Call.clock_monotonic.Response, try client.call(Call.clock_monotonic, .{}));
    const find_filesystem = Call.fs_find_filesystem;
    const filesystem_name = "SYS";
    const filesystem = try checked(find_filesystem.Response, try client.call(find_filesystem, .{ .name = .{ .literal = filesystem_name } }));
    if (filesystem != .system)
        return error.SystemFilesystemNotFound;

    const invalid_filesystem = try checked(find_filesystem.Response, try client.call(find_filesystem, .{ .name = .{ .literal = "SYS:" } }));
    if (invalid_filesystem != .invalid)
        return error.InvalidFilesystemNameAccepted;

    const name = try checked(Call.process_get_file_name.Response, try client.call(Call.process_get_file_name, .{
        .target = rpc.wire.address(@FieldType(Call.process_get_file_name.Request, "target"), 0),
    }));
    var name_buffer: [32]u8 = undefined;
    var name_writer: std.Io.Writer = .fixed(&name_buffer);
    try check_status(try client.read(name.address, name.count, &name_writer), .success);
    if (!std.mem.eql(u8, name_writer.buffered(), "remote-rpc.ashex"))
        return error.UnexpectedCallerProcess;

    switch (try client.call(Call.io_serial_open, .{ .id = @fromBackingInt(1) })) {
        .ok => return error.SerialWasAlreadyOpen,
        .status => |code| try check_status(code, @fromBackingInt(@backingInt(Call.io_serial_open.Error_Code.ResourceBusy))),
    }

    var empty: std.Io.Writer = .fixed(&.{});
    try check_status(try client.call_raw(Call.process_thread_spawn.id, &.{}, &empty), rpc.wire.Status.unsupported);
    try check_status(try client.call_raw(0xFFFF_FFFB, &.{}, &empty), rpc.wire.Status.unknown_syscall);

    // One downstream payload reaches the 8 KiB boundary, and the complete
    // memory range travels back in one upstream frame.
    const len = 72 * 1024;
    const ptr = try checked(u32, try client.alloc(len, 64));
    if (ptr % 64 != 0)
        return error.BadAllocationAlignment;
    errdefer _ = client.free(ptr) catch .success;
    var pattern: [len]u8 = undefined;
    for (&pattern, 0..) |*byte, i| {
        byte.* = @truncate(i ^ (i >> 8));
    }
    @memcpy(pattern[0..filesystem_name.len], filesystem_name);
    try check_status(try client.write(ptr, &pattern), .success);
    const referenced_filesystem = try checked(find_filesystem.Response, try client.call(find_filesystem, .{ .name = .{ .reference = .{ .address = ptr, .count = filesystem_name.len } } }));
    if (referenced_filesystem != filesystem)
        return error.SystemFilesystemNotFound;

    var copy: [len]u8 = undefined;
    var copy_writer: std.Io.Writer = .fixed(&copy);
    try check_status(try client.read(ptr, len, &copy_writer), .success);
    if (!std.mem.eql(u8, &pattern, copy_writer.buffered()))
        return error.MemoryRoundTripMismatch;
    try check_status(try client.free(ptr), .success);

    const handle = try checked(Call.shm_create.Response, try client.call(Call.shm_create, .{ .size = 32 }));
    defer _ = client.call(Call.resources_release, .{ .resource = @fromBackingInt(@intCast(rpc.wire.address_bits(handle))) }) catch {};
    const shared = try checked(Call.shm_get_pointer.Response, try client.call(Call.shm_get_pointer, .{ .handle = handle }));
    const target_address = rpc.wire.address_bits(shared);
    try check_status(try client.write(target_address, "shared memory"), .success);
    var shared_bytes: [13]u8 = undefined;
    var shared_writer: std.Io.Writer = .fixed(&shared_bytes);
    try check_status(try client.read(target_address, shared_bytes.len, &shared_writer), .success);
    if (!std.mem.eql(u8, shared_writer.buffered(), "shared memory"))
        return error.SharedMemoryMismatch;

    const now = try checked(Call.clock_monotonic.Response, try client.call(Call.clock_monotonic, .{}));
    const deadline: @TypeOf(now) = @fromBackingInt(@intCast(@backingInt(now) + 2 * std.time.ns_per_s));
    var ids: [16]u32 = undefined;
    for (&ids) |*id| {
        id.* = try checked(u32, try client.schedule(Timer, .{ .timeout = deadline }));
    }

    const cancelled = ids[ids.len - 1];
    try check_status(try client.cancel(cancelled), .success);
    try check_status(try client.cancel(cancelled), @fromBackingInt(@backingInt(Call.overlapped_cancel.Error_Code.Unscheduled)));

    ids[ids.len - 1] = try checked(u32, try client.schedule(Timer, .{ .timeout = now }));
    _ = try checked(Call.clock_monotonic.Response, try client.call(Call.clock_monotonic, .{}));

    var seen: [ids.len]bool = @splat(false);
    for (0..ids.len) |_| {
        const completion = try client.next_completion();
        defer completion.deinit(client.allocator);
        const index = std.mem.indexOfScalar(u32, &ids, completion.id) orelse return error.UnexpectedArcCompletion;
        if (seen[index])
            return error.DuplicateArcCompletion;
        seen[index] = true;
        _ = try checked(Timer.Response, try completion.decode(Timer));
    }
    try check_status(try client.cancel(ids[ids.len - 1]), @fromBackingInt(@backingInt(Call.overlapped_cancel.Error_Code.Unscheduled)));
}

fn checked(comptime T: type, result: rpc.Result(T)) !T {
    switch (result) {
        .ok => |value| return value,
        .status => |code| {
            try check_status(code, .success);
            unreachable;
        },
    }
}

fn check_status(actual: rpc.wire.Status, expected: rpc.wire.Status) !void {
    if (actual == expected)
        return;
    std.log.err("RPC status {d}, expected {d}", .{ @backingInt(actual), @backingInt(expected) });
    return error.UnexpectedRemoteStatus;
}
