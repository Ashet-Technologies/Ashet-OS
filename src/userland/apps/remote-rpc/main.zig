const std = @import("std");
const ashet = @import("ashet");
const abi = ashet.abi;
const serial = abi.io.serial;
const wire = @import("wire");
const generated = @import("rpc-abi");

pub fn main() !void {
    const port = serial.open(@fromBackingInt(@intCast(1))) catch |err| switch (err) {
        error.NotFound => {
            std.log.err("Could not open serial port 2", .{});
            return;
        },

        else => |e| return e,
    };
    defer port.release();

    const allocator = ashet.process.mem.allocator();
    var server: Server = .{
        .port = port,
        .allocations = .init(allocator),
        .allocator = allocator,
    };
    defer server.allocations.deinit();

    std.log.info("remote-rpc listening on COM2", .{});
    try server.run();
}

const Server = struct {
    const Block = struct { len: u32, alignment: std.mem.Alignment };
    const ARC = abi.overlapped.ARC;
    const Schedule_Error = generated.Call.overlapped_schedule.Error_Code;
    const Cancel_Error = generated.Call.overlapped_cancel.Error_Code;
    const ACK = struct {
        server: *Server,
        id: u32,

        /// Acknowledges a syscall before invoking it when it cannot return.
        pub fn send(ack: ACK) !void {
            try ack.server.reply(ack.id, .success, &.{});
        }
    };

    port: serial.SerialPort,
    allocations: std.AutoHashMap(u32, Block),
    allocator: std.mem.Allocator,
    receiver: wire.Aligned_Receiver(generated.request_alignment) = .{},
    pending: std.DoublyLinkedList = .{},
    ready: std.DoublyLinkedList = .{},
    read: Transport_ARC(serial.Read) = .{},
    read_timer: Transport_ARC(abi.clock.Timer) = .{},
    timer_armed: bool = false,

    const Event = struct {
        completed: bool = false,

        fn schedule(event: *Event, arc: *ARC) !void {
            event.completed = false;
            arc.tag = @intFromPtr(event);
            try ashet.overlapped.schedule(arc);
        }

        fn from_arc(arc: *const ARC) *Event {
            return @ptrFromInt(arc.tag);
        }
    };

    const Scheduled = struct {
        id: u32,
        arc: *ARC,
        event: Event = .{},
        link: std.DoublyLinkedList.Node = .{},
    };

    fn Transport_ARC(comptime Operation: type) type {
        return struct {
            event: Event = .{},
            operation: Operation = undefined,

            fn schedule(transport: *@This(), operation: Operation) !void {
                transport.operation = operation;
                try transport.event.schedule(&transport.operation.arc);
            }
        };
    }

    fn run(server: *Server) !void {
        try server.start_read();
        while (true) {
            // Deliver harvested host completions before handling a new
            // request, which could cancel one of those same operations.
            if (server.ready.popFirst()) |link| {
                try server.complete(@fieldParentPtr("link", link));
            } else if (server.read.event.completed) {
                try server.receive();
            } else if (server.read_timer.event.completed) {
                try server.read_timed_out();
            } else {
                try server.collect_completion(null);
            }
        }
    }

    fn collect_completion(server: *Server, writing: ?*const ARC) !void {
        var buffer: [1]*ARC = undefined;
        const completed = try ashet.overlapped.await_completion(&buffer, .{
            .wait = .wait_one,
            .thread_affinity = .this_thread,
        });
        const arc = completed[0];
        if (arc == &server.read.operation.arc or arc == &server.read_timer.operation.arc or arc == writing) {
            Event.from_arc(arc).completed = true;
            return;
        }

        // Raw ABI calls share this queue and can supply arbitrary tags.
        var link = server.pending.first;
        while (link) |node| : (link = node.next) {
            const pending: *Scheduled = @fieldParentPtr("link", node);
            if (arc == pending.arc and arc.tag == @intFromPtr(&pending.event)) {
                const event = Event.from_arc(arc);
                const scheduled: *Scheduled = @alignCast(@fieldParentPtr("event", event));
                server.pending.remove(&scheduled.link);
                server.ready.append(&scheduled.link);
                return;
            }
        }
    }

    fn find_scheduled(server: *const Server, id: u32) ?*Scheduled {
        var link = server.pending.first;
        while (link) |node| : (link = node.next) {
            const scheduled: *Scheduled = @fieldParentPtr("link", node);
            if (scheduled.id == id)
                return scheduled;
        }
        return null;
    }

    fn start_read(server: *Server) !void {
        const buffer = server.receiver.read_buffer();
        if (server.receiver.len != 0) {
            const deadline = abi.clock.monotonic().increment_by(abi.Duration.from_ms(1000));
            try server.read_timer.schedule(.init(deadline));
            server.timer_armed = true;
        }
        try server.read.schedule(.init(server.port, buffer[0..@min(buffer.len, 512)]));
    }

    fn receive(server: *Server) !void {
        server.read.event.completed = false;
        if (server.timer_armed and !server.read_timer.event.completed) {
            abi.overlapped.cancel(&server.read_timer.operation.arc) catch |err| switch (err) {
                error.Completed => {},
                else => return err,
            };
        }
        server.timer_armed = false;
        server.read_timer.event.completed = false;

        const read = &server.read.operation;
        try read.check_error();
        if (read.outputs.stop_reason == .none) {
            if (server.receiver.received(read.outputs.read)) |frame| {
                try server.handle(frame);
            }
        } else {
            server.receiver.reset();
        }

        try server.start_read();
    }

    fn read_timed_out(server: *Server) !void {
        server.timer_armed = false;
        server.read_timer.event.completed = false;
        abi.overlapped.cancel(&server.read.operation.arc) catch |err| switch (err) {
            error.Completed => {
                server.read.event.completed = true;
                return;
            },
            else => return err,
        };
        server.receiver.reset();
        try server.start_read();
    }

    fn handle(server: *Server, frame: wire.Frame) !void {
        switch (frame.header) {
            .call => |call| {
                if (std.enums.fromInt(wire.Memory_Call, call.syscall)) |memory_call|
                    return server.memory(call.id, memory_call, frame.payload);
                var output: std.Io.Writer.Allocating = .init(server.allocator);
                defer output.deinit();
                const status = try generated.invoke(call.syscall, frame.payload, &output.writer, ACK{ .server = server, .id = call.id });
                try server.reply(call.id, status, output.written());
            },
            .schedule => |request| try server.schedule(request.id, request.arc_type, frame.payload),
            .cancel => |request| {
                if (frame.payload.len != 0)
                    return server.reply(request.id, wire.Status.bad_payload, &.{});
                try server.cancel(request.id, request.schedule_id);
            },
            .@"return", .completed => unreachable,
        }
    }

    fn schedule(server: *Server, id: u32, arc_type: u32, payload: []const u8) !void {
        if (server.find_scheduled(id) != null)
            return server.reply(id, wire.Status.busy, &.{});

        const arc = generated.create_arc(arc_type, server.allocator, payload) catch |err|
            return server.reply(id, wire.Status.from_error(err), &.{});
        const scheduled = server.allocator.create(Scheduled) catch {
            generated.destroy_arc(server.allocator, arc);
            return server.reply(id, wire.Status.out_of_memory, &.{});
        };
        scheduled.* = .{ .id = id, .arc = arc };
        scheduled.event.schedule(arc) catch |err| {
            generated.destroy_arc(server.allocator, arc);
            server.allocator.destroy(scheduled);
            const status: Schedule_Error = switch (err) {
                error.AlreadyScheduled => .AlreadyScheduled,
                error.SystemResources => .SystemResources,
                error.Unexpected => return server.reply(id, wire.Status.from_error(error.Unexpected), &.{}),
            };
            return server.reply(id, @fromBackingInt(@backingInt(status)), &.{});
        };
        server.pending.append(&scheduled.link);
        try server.reply(id, .success, &.{});
    }

    fn cancel(server: *Server, id: u32, schedule_id: u32) !void {
        const scheduled = server.find_scheduled(schedule_id) orelse
            return server.reply(id, @fromBackingInt(@backingInt(Cancel_Error.Unscheduled)), &.{});
        abi.overlapped.cancel(scheduled.arc) catch |err| switch (err) {
            error.Completed => {
                server.pending.remove(&scheduled.link);
                server.reply(id, @fromBackingInt(@backingInt(Cancel_Error.Completed)), &.{}) catch |reply_error| {
                    server.destroy_scheduled(scheduled);
                    return reply_error;
                };
                return server.complete(scheduled);
            },
            error.Unscheduled => {
                server.pending.remove(&scheduled.link);
                server.destroy_scheduled(scheduled);
                return server.reply(id, @fromBackingInt(@backingInt(Cancel_Error.Unscheduled)), &.{});
            },
            error.Unexpected => return server.reply(id, wire.Status.from_error(error.Unexpected), &.{}),
        };
        server.pending.remove(&scheduled.link);
        server.destroy_scheduled(scheduled);
        try server.reply(id, .success, &.{});
    }

    fn complete(server: *Server, scheduled: *Scheduled) !void {
        defer server.destroy_scheduled(scheduled);
        var output: std.Io.Writer.Allocating = .init(server.allocator);
        defer output.deinit();
        const status = try generated.complete_arc(scheduled.arc, &output.writer);
        try server.send(.{ .completed = .{ .id = scheduled.id, .status = status } }, output.written());
    }

    fn destroy_scheduled(server: *Server, scheduled: *Scheduled) void {
        generated.destroy_arc(server.allocator, scheduled.arc);
        server.allocator.destroy(scheduled);
    }

    fn memory(server: *Server, id: u32, call: wire.Memory_Call, payload: []const u8) !void {
        if (payload.len < 4)
            return server.reply(id, wire.Status.bad_payload, &.{});
        const word = std.mem.readInt(u32, payload[0..4], .little);
        const rest = payload[4..];
        switch (call) {
            .alloc => {
                if (rest.len != 4)
                    return server.reply(id, wire.Status.bad_payload, &.{});
                const alignment = std.mem.readInt(u32, rest[0..4], .little);
                if (word == 0 or !std.math.isPowerOfTwo(alignment))
                    return server.reply(id, wire.Status.bad_payload, &.{});
                const block: Block = .{ .len = word, .alignment = .fromByteUnits(alignment) };
                const ptr = server.allocator.rawAlloc(block.len, block.alignment, @returnAddress()) orelse
                    return server.reply(id, wire.Status.out_of_memory, &.{});
                const address = @intFromPtr(ptr);
                server.allocations.put(address, block) catch {
                    server.allocator.rawFree(ptr[0..block.len], block.alignment, @returnAddress());
                    return server.reply(id, wire.Status.out_of_memory, &.{});
                };
                var result: [4]u8 = undefined;
                std.mem.writeInt(u32, &result, address, .little);
                return server.reply(id, .success, &result);
            },
            .free => {
                if (rest.len != 0)
                    return server.reply(id, wire.Status.bad_payload, &.{});
                const block = server.allocations.fetchRemove(word) orelse
                    return server.reply(id, wire.Status.invalid_allocation, &.{});
                const ptr: [*]u8 = @ptrFromInt(word);
                server.allocator.rawFree(ptr[0..block.value.len], block.value.alignment, @returnAddress());
            },
            .write => {
                if (!valid_range(word, rest.len))
                    return server.reply(id, wire.Status.bad_payload, &.{});
                if (rest.len != 0) {
                    const destination: [*]allowzero u8 = @ptrFromInt(word);
                    @memcpy(destination[0..rest.len], rest);
                }
            },
            .read => {
                if (rest.len != 4)
                    return server.reply(id, wire.Status.bad_payload, &.{});
                const count = std.mem.readInt(u32, rest[0..4], .little);
                if (!valid_range(word, count))
                    return server.reply(id, wire.Status.bad_payload, &.{});
                const source: [*]allowzero const u8 = @ptrFromInt(word);
                // Copy in send() so the CRC covers the exact bytes transmitted,
                // even if another task modifies the source during a dump.
                return server.reply(id, .success, if (count == 0) &.{} else source[0..count]);
            },
        }
        try server.reply(id, .success, &.{});
    }

    fn valid_range(address: u32, count: usize) bool {
        return @as(u64, address) + count <= @as(u64, 1) << 32;
    }

    fn reply(server: *Server, id: u32, status: wire.Status, payload: []allowzero const u8) !void {
        try server.send(.{ .@"return" = .{ .id = id, .status = status } }, payload);
    }

    fn send(server: *Server, header: wire.Header, payload: []allowzero const u8) !void {
        var checksum = wire.CRC.init();
        const bytes = header.encode(@intCast(payload.len));
        checksum.update(&bytes);
        try server.write_all(&bytes);
        var remaining = payload;
        var buffer: [512]u8 = undefined;
        while (remaining.len != 0) {
            const chunk = buffer[0..@min(buffer.len, remaining.len)];
            @memcpy(chunk, remaining[0..chunk.len]);
            checksum.update(chunk);
            try server.write_all(chunk);
            remaining = remaining[chunk.len..];
        }
        var trailer: [4]u8 = undefined;
        std.mem.writeInt(u32, &trailer, checksum.final(), .little);
        try server.write_all(&trailer);
    }

    fn write_all(server: *Server, bytes: []const u8) !void {
        var write: Transport_ARC(serial.Write) = .{};
        try write.schedule(.init(server.port, bytes));
        errdefer abi.overlapped.cancel(&write.operation.arc) catch {};

        // Other ARCs can complete during an outgoing frame. Defer their
        // dispatch so their replies cannot interleave with these bytes.
        while (!write.event.completed) {
            try server.collect_completion(&write.operation.arc);
        }
        try write.operation.check_error();
    }
};
