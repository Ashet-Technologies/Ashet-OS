const std = @import("std");
const qmp = @import("zqmp");

const greeting_wire =
    "{\"QMP\":{\"version\":{\"qemu\":{\"major\":11,\"minor\":1,\"micro\":3},\"package\":\"\"},\"capabilities\":[\"oob\"]}}\r\n";

test "the complete system-emulator schema is generated" {
    try std.testing.expectEqual(243, @typeInfo(qmp.Command).@"enum".field_names.len);
    try std.testing.expectEqual(57, @typeInfo(qmp.EventKind).@"enum".field_names.len);
}

test "typed command and integer ID" {
    var storage: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    try qmp.Encoder.init(&writer).send(.@"query-status", .{}, std.math.maxInt(u64));
    try std.testing.expectEqualStrings("{\"execute\":\"query-status\",\"id\":18446744073709551615}\r\n", writer.buffered());
}

test "known event and matching typed reply survive a later read" {
    var reader: std.Io.Reader = .fixed(
        "{\r\n \"event\": \"STOP\",\r\n \"timestamp\": {\"seconds\": -1, \"microseconds\": -1}\r\n}\r\n" ++
            "{\"id\":3,\"return\":{\"status\":\"running\",\"running\":true}}\r\n",
    );
    var decoder: qmp.Decoder = .init(&reader);
    try decoder.expectReply(.@"query-status", 3);
    var event = try decoder.read(std.testing.allocator);
    defer event.deinit();
    var reply = try decoder.read(std.testing.allocator);
    defer reply.deinit();
    try std.testing.expectEqual(.STOP, std.meta.activeTag(event.value.event.data));
    try std.testing.expectEqual(-1, event.value.event.timestamp.seconds);
    try std.testing.expect(reply.value.reply.result.success.@"query-status".running);
}

test "all typed command encoders compile" {
    @setEvalBranchQuota(20_000);
    inline for (@typeInfo(qmp.Command).@"enum".field_names) |name| {
        const command = @field(qmp.Command, name);
        const Check = struct {
            fn send(encoder: qmp.Encoder, args: qmp.Args(command)) qmp.Encoder.Error!void {
                try encoder.send(command, args, null);
            }
        };
        std.mem.doNotOptimizeAway(&Check.send);
    }
}

test "flat union command arguments use QAPI wire names" {
    var storage: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    try qmp.Encoder.init(&writer).send(.@"blockdev-add", .{
        .common = .{ .@"node-name" = "base" },
        .variant = .{ .file = .{ .filename = "/tmp/disk" } },
    }, 8);
    try std.testing.expectEqualStrings(
        "{\"execute\":\"blockdev-add\",\"arguments\":{\"node-name\":\"base\",\"driver\":\"file\",\"filename\":\"/tmp/disk\"},\"id\":8}\r\n",
        writer.buffered(),
    );
}

test "dynamic device properties and invalid arguments are checked before writing" {
    var storage: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    const encoder: qmp.Encoder = .init(&writer);
    try std.testing.expectError(error.InvalidArguments, encoder.send(.device_add, .{
        .driver = "example",
        .properties = &.{.{ .name = "driver", .value = .{ .string = "duplicate" } }},
    }, null));
    try std.testing.expectError(error.InvalidArguments, encoder.send(.device_add, .{
        .driver = "\xff",
    }, null));
    try std.testing.expectError(error.InvalidArguments, encoder.send(.device_add, .{
        .driver = "example",
        .properties = &.{.{ .name = "uint", .value = .{ .number_string = "1, \"id\": 3" } }},
    }, null));
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);

    try encoder.send(.device_add, .{
        .driver = "example",
        .id = "test",
        .properties = &.{
            .{ .name = "uint", .value = .{ .number_string = "18446744073709551615" } },
            .{ .name = "escape", .value = .{ .string = "a\nb" } },
        },
    }, null);
    try std.testing.expectEqualStrings(
        "{\"execute\":\"device_add\",\"arguments\":{\"driver\":\"example\",\"id\":\"test\",\"uint\":18446744073709551615,\"escape\":\"a\\nb\"}}\r\n",
        writer.buffered(),
    );
}

const Fragmented = struct {
    interface: std.Io.Reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },
    remaining: []const u8,

    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Fragmented = @fieldParentPtr("interface", reader);
        if (self.remaining.len == 0) return error.EndOfStream;
        if (limit == .nothing) return 0;
        try writer.writeByte(self.remaining[0]);
        self.remaining = self.remaining[1..];
        return 1;
    }
};

test "client handshake and explicit event delivery on fragmented input" {
    var input: Fragmented = .{
        .remaining = greeting_wire ++
            "{\"return\":{},\"id\":1}\r\n" ++
            "{\"return\":false,\"id\":999}\r\n" ++
            "{\"data\":{\"raw\":\"}\\\"{\"},\"timestamp\":{\"microseconds\":0,\"seconds\":1},\"event\":\"FUTURE_\\u0045VENT\"}\r\n" ++
            "{\"return\":{\"running\":false,\"status\":\"paused\"},\"id\":2}\r\n",
    };
    var storage: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    var client: qmp.Client = .init(&input.interface, &writer);
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.GreetingRequired, client.send(.@"query-status", .{}));
    var greeting = try client.read(allocator);
    defer greeting.deinit();
    try std.testing.expectEqual(11, greeting.value.greeting.version.qemu.major);
    try std.testing.expectError(error.CapabilitiesRequired, client.send(.@"query-status", .{}));
    try std.testing.expectEqual(1, try client.send(.qmp_capabilities, .{}));
    var negotiated = try client.read(allocator);
    defer negotiated.deinit();
    try std.testing.expectEqual(.qmp_capabilities, negotiated.value.reply.command.?);

    try std.testing.expectEqual(2, try client.send(.@"query-status", .{}));
    try std.testing.expectError(error.CommandPending, client.send(.quit, .{}));
    var event = try client.read(allocator);
    defer event.deinit();
    var status = try client.read(allocator);
    defer status.deinit();
    try std.testing.expectEqualStrings("FUTURE_EVENT", event.value.event.data.unknown.name);
    try std.testing.expectEqualStrings("{\"raw\":\"}\\\"{\"}", event.value.event.data.unknown.data_json.?);
    try std.testing.expectEqual(.paused, status.value.reply.result.success.@"query-status".status);
    try std.testing.expectError(error.EndOfStream, client.read(allocator));
    try std.testing.expectError(error.SessionClosed, client.send(.quit, .{}));
}

test "malformed envelopes, truncated frames and missing typed fields" {
    const Case = struct { wire: []const u8, err: qmp.Decoder.Error };
    for ([_]Case{
        .{ .wire = "{\"return\":[}\r\n", .err = error.InvalidJson },
        .{ .wire = "{\"return\":tru}\r\n", .err = error.InvalidJson },
        .{ .wire = "{\"return\":{},\"error\":{}}\r\n", .err = error.InvalidEnvelope },
        .{ .wire = "{\"return\":{},\"id\":1,\"id\":1}\r\n", .err = error.InvalidEnvelope },
        .{ .wire = "{\"event\":\"STOP\"}\r\n", .err = error.InvalidEnvelope },
        .{ .wire = "{\"id\":1,\"return\":{}}\r\n", .err = error.InvalidPayload },
        .{ .wire = "{\"return\":{}}\r", .err = error.TruncatedMessage },
    }) |case| {
        var reader: std.Io.Reader = .fixed(case.wire);
        var decoder: qmp.Decoder = .init(&reader);
        try decoder.expectReply(.@"query-status", 1);
        try std.testing.expectError(case.err, decoder.read(std.testing.allocator));
    }
}

fn readOwnedMessage(allocator: std.mem.Allocator) !void {
    var reader: std.Io.Reader = .fixed(
        "{\"data\":{\"device\":\"dev\\u0020one\",\"path\":\"/machine/peripheral/dev\"}," ++
            "\"timestamp\":{\"seconds\":1,\"microseconds\":0},\"event\":\"DEVICE_DELETED\"}\r\n",
    );
    var decoder: qmp.Decoder = .init(&reader);
    var message = try decoder.read(allocator);
    defer message.deinit();
    try std.testing.expectEqualStrings("dev one", message.value.event.data.DEVICE_DELETED.device.?);
}

test "a read releases its arena after success and on each allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readOwnedMessage, .{});
}

test "a known alternate distinguishes explicit null from an absent field" {
    var reader: std.Io.Reader = .fixed(
        "{\"return\":{\"tls-creds\":null,\"tls-hostname\":\"local\"},\"id\":1}\r\n",
    );
    var decoder: qmp.Decoder = .init(&reader);
    try decoder.expectReply(.@"query-migrate-parameters", 1);
    var result = try decoder.read(std.testing.allocator);
    defer result.deinit();
    const parameters = result.value.reply.result.success.@"query-migrate-parameters";
    try std.testing.expectEqual(.n, std.meta.activeTag(parameters.@"tls-creds".?));
    try std.testing.expectEqualStrings("local", parameters.@"tls-hostname".?.s);
    try std.testing.expectEqual(null, parameters.@"tls-authz");
}

test "a decoded QAPI any array retains its allocator across reads" {
    var reader: std.Io.Reader = .fixed(
        "{\"return\":[\"first\"],\"id\":1}\r\n" ++
            "{\"return\":{},\"id\":2}\r\n",
    );
    var decoder: qmp.Decoder = .init(&reader);
    try decoder.expectReply(.@"qom-get", 1);
    var first = try decoder.read(std.testing.allocator);
    defer first.deinit();
    var second = try decoder.read(std.testing.allocator);
    defer second.deinit();

    const array = &first.value.reply.result.success.@"qom-get".array;
    for (0..100) |_| try array.append(.null);
    try std.testing.expectEqualStrings("first", array.items[0].string);
    try std.testing.expectEqual(101, array.items.len);
}

test "an ID-less error is delivered and closes a session with a pending command" {
    var reader: std.Io.Reader = .fixed(
        greeting_wire ++ "{\"error\":{\"class\":\"GenericError\",\"desc\":\"bad input\"}}\r\n",
    );
    var storage: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    var client: qmp.Client = .init(&reader, &writer);
    var greeting = try client.read(std.testing.allocator);
    defer greeting.deinit();
    _ = try client.send(.qmp_capabilities, .{});

    var reply = try client.read(std.testing.allocator);
    defer reply.deinit();
    try std.testing.expectEqual(null, reply.value.reply.id);
    try std.testing.expectEqualStrings("GenericError", reply.value.reply.result.failure.class);
    try std.testing.expectEqualStrings("bad input", reply.value.reply.result.failure.desc);
    try std.testing.expectError(error.SessionClosed, client.read(std.testing.allocator));
}

test "a write failure invalidates the client" {
    var reader: std.Io.Reader = .fixed(greeting_wire);
    var storage: [8]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    var client: qmp.Client = .init(&reader, &writer);
    var greeting = try client.read(std.testing.allocator);
    defer greeting.deinit();

    try std.testing.expectError(error.WriteFailed, client.send(.qmp_capabilities, .{}));
    try std.testing.expectError(error.SessionClosed, client.send(.qmp_capabilities, .{}));
}
