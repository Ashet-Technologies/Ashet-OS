const std = @import("std");
const codec = @import("codec");

pub const qapi = @import("qapi");
pub const Command = qapi.Command;
pub const Args = qapi.Args;
pub const Result = qapi.Result;
pub const EventKind = qapi.EventKind;
pub const EventData = qapi.EventData;

const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const Encoder = struct {
    writer: *Writer,

    pub fn init(writer: *Writer) Encoder {
        return .{ .writer = writer };
    }

    pub const Error = Writer.Error || codec.ValidationError;

    /// A WriteFailed error can leave a partial command on the transport.
    pub fn send(self: Encoder, comptime command: Command, args: Args(command), id: ?u64) Error!void {
        if (command == .device_add) {
            try codec.validateDevice(args);
        } else {
            try codec.validate(args, 1);
        }

        var json: std.json.Stringify = .{
            .writer = self.writer,
            .options = .{ .emit_null_optional_fields = false },
        };
        try json.beginObject();
        try json.objectField("execute");
        try json.write(@tagName(command));
        if (@typeInfo(Args(command)).@"struct".field_names.len != 0) {
            try json.objectField("arguments");
            try json.write(args);
        }
        if (id) |request_id| {
            try json.objectField("id");
            try json.write(request_id);
        }
        try json.endObject();
        try self.writer.writeAll("\r\n");
        try self.writer.flush();
    }
};

pub const Greeting = struct {
    version: qapi.types.VersionInfo,
    capabilities: []const []const u8,
};

pub const Timestamp = struct {
    seconds: i64,
    microseconds: i64,
};

pub const Event = struct {
    timestamp: Timestamp,
    data: qapi.EventDataUnion,
};

pub const RemoteError = struct {
    class: []const u8,
    desc: []const u8,
};

pub const Reply = struct {
    /// Contains the original JSON ID, including nonnumeric or null IDs.
    id_json: ?[]const u8,
    /// Set for a nonnegative integer ID in the encoder's request ID range.
    id: ?u64,
    /// Set when this reply matches the decoder's registered expectation.
    command: ?Command,
    result: union(enum) {
        success: qapi.Success,
        untyped: []const u8,
        failure: RemoteError,
    },
};

pub const Message = union(enum) {
    greeting: Greeting,
    reply: Reply,
    event: Event,
};

/// Owns every slice and pointer in value. Move this handle or retain it until
/// deinit; copying the handle does not create shared ownership.
pub const ParsedMessage = struct {
    value: Message,
    arena: *std.heap.ArenaAllocator,

    pub fn deinit(self: *ParsedMessage) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

pub const Decoder = struct {
    reader: *Reader,
    expected: ?Expectation = null,

    const Expectation = struct { id: u64, command: Command };

    pub const Error = Reader.Error || Allocator.Error || error{
        TruncatedMessage,
        InvalidJson,
        InvalidEnvelope,
        InvalidPayload,
        NestingTooDeep,
    };

    pub fn init(reader: *Reader) Decoder {
        return .{ .reader = reader };
    }

    /// The matching reply is decoded with the selected command's result type.
    /// Other replies still expose their IDs and raw payloads.
    pub fn expectReply(self: *Decoder, command: Command, id: u64) error{CommandPending}!void {
        if (self.expected != null) return error.CommandPending;
        self.expected = .{ .command = command, .id = id };
    }

    pub fn read(self: *Decoder, allocator: Allocator) Error!ParsedMessage {
        try startFrame(self.reader);
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(allocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }
        const backing = arena.allocator();
        const frame = try readFrame(self.reader, backing);
        const value = try self.decodeFrame(backing, frame);
        return .{ .arena = arena, .value = value };
    }

    fn decodeFrame(self: *Decoder, allocator: Allocator, frame: []const u8) Error!Message {
        const envelope = try Envelope.parse(allocator, frame);
        const kind_count = @as(u8, @intFromBool(envelope.QMP != null)) +
            @as(u8, @intFromBool(envelope.event != null)) +
            @as(u8, @intFromBool(envelope.@"return" != null)) +
            @as(u8, @intFromBool(envelope.@"error" != null));
        if (kind_count != 1) return error.InvalidEnvelope;
        if (envelope.QMP) |raw| {
            return .{ .greeting = try decodePayload(Greeting, allocator, raw) };
        }
        if (envelope.event) |raw| {
            const name = try decodeString(allocator, raw);
            const timestamp_raw = envelope.timestamp orelse return error.InvalidEnvelope;
            if (envelope.data) |data| {
                if (data[0] != '{') return error.InvalidEnvelope;
            }
            const data = if (std.meta.stringToEnum(EventKind, name)) |event|
                try decodeEvent(event, allocator, envelope.data orelse "{}")
            else
                qapi.EventDataUnion{ .unknown = .{ .name = name, .data_json = envelope.data } };
            return .{ .event = .{
                .timestamp = try decodePayload(Timestamp, allocator, timestamp_raw),
                .data = data,
            } };
        }
        const id = if (envelope.id) |raw| std.fmt.parseInt(u64, raw, 10) catch null else null;
        const command = if (self.expected) |expected|
            if (id == expected.id) expected.command else null
        else
            null;

        var reply: Reply = .{ .id_json = envelope.id, .id = id, .command = command, .result = undefined };
        if (envelope.@"error") |raw| {
            reply.result = .{ .failure = try decodePayload(RemoteError, allocator, raw) };
        } else if (command) |tag| {
            reply.result = .{ .success = try decodeSuccess(tag, allocator, envelope.@"return".?) };
        } else {
            reply.result = .{ .untyped = envelope.@"return".? };
        }
        if (command != null) self.expected = null;
        return .{ .reply = reply };
    }
};

const Envelope = struct {
    QMP: ?[]const u8 = null,
    @"return": ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    id: ?[]const u8 = null,
    event: ?[]const u8 = null,
    data: ?[]const u8 = null,
    timestamp: ?[]const u8 = null,

    fn parse(allocator: Allocator, frame: []const u8) Decoder.Error!Envelope {
        var scanner = std.json.Scanner.initCompleteInput(allocator, frame);
        defer scanner.deinit();

        if ((scanner.next() catch |err| return jsonError(err)) != .object_begin) return error.InvalidEnvelope;
        var envelope: Envelope = .{};
        while (true) {
            const key = switch (scanner.nextAlloc(allocator, .alloc_if_needed) catch |err| return jsonError(err)) {
                .object_end => break,
                .string, .allocated_string => |text| text,
                else => return error.InvalidJson,
            };
            const raw = codec.takeValue(&scanner) catch |err| return jsonError(err);
            inline for (@typeInfo(Envelope).@"struct".field_names) |name| {
                if (std.mem.eql(u8, key, name)) {
                    const field = &@field(envelope, name);
                    if (field.* != null) return error.InvalidEnvelope;
                    field.* = raw;
                }
            }
        }
        if ((scanner.next() catch |err| return jsonError(err)) != .end_of_document) return error.InvalidJson;
        return envelope;
    }
};

fn jsonError(err: anyerror) Decoder.Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
}

fn decodePayload(comptime T: type, allocator: Allocator, raw: []const u8) Decoder.Error!T {
    return codec.decode(T, allocator, raw) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPayload,
    };
}

fn decodeString(allocator: Allocator, raw: []const u8) Decoder.Error![]const u8 {
    if (raw[0] != '"') return error.InvalidPayload;
    return decodePayload([]const u8, allocator, raw);
}

fn decodeEvent(event: EventKind, allocator: Allocator, raw: []const u8) Decoder.Error!qapi.EventDataUnion {
    return switch (event) {
        inline else => |tag| @unionInit(qapi.EventDataUnion, @tagName(tag), try decodePayload(EventData(tag), allocator, raw)),
    };
}

fn decodeSuccess(command: Command, allocator: Allocator, raw: []const u8) Decoder.Error!qapi.Success {
    return switch (command) {
        inline else => |tag| @unionInit(qapi.Success, @tagName(tag), try decodePayload(Result(tag), allocator, raw)),
    };
}

fn readByte(reader: *Reader) Reader.Error!u8 {
    var byte: [1]u8 = undefined;
    try reader.readSliceAll(&byte);
    return byte[0];
}

fn frameByte(reader: *Reader) Decoder.Error!u8 {
    return readByte(reader) catch |err| switch (err) {
        error.EndOfStream => error.TruncatedMessage,
        else => |read_err| read_err,
    };
}

fn startFrame(reader: *Reader) Decoder.Error!void {
    var first = try readByte(reader);
    while (std.ascii.isWhitespace(first)) first = try readByte(reader);
    if (first != '{') return error.InvalidEnvelope;
}

fn readFrame(reader: *Reader, allocator: Allocator) Decoder.Error![]const u8 {
    var frame: std.ArrayList(u8) = .empty;
    try frame.append(allocator, '{');
    var pending_close: [codec.max_depth]u8 = undefined;
    pending_close[0] = '}';
    var depth: usize = 1;
    var in_string = false;
    var escaped = false;
    while (depth != 0) {
        const byte = try frameByte(reader);
        try frame.append(allocator, byte);
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else switch (byte) {
                '\\' => escaped = true,
                '"' => in_string = false,
                '\r', '\n' => return error.InvalidJson,
                else => {},
            }
        } else switch (byte) {
            '"' => in_string = true,
            '{', '[' => {
                if (depth == pending_close.len) return error.NestingTooDeep;
                pending_close[depth] = if (byte == '{') '}' else ']';
                depth += 1;
            },
            '}', ']' => {
                depth -= 1;
                if (pending_close[depth] != byte) return error.InvalidJson;
            },
            else => {},
        }
    }

    var ending = try frameByte(reader);
    while (ending == ' ' or ending == '\t') ending = try frameByte(reader);
    if (ending == '\r') ending = try frameByte(reader);
    if (ending != '\n') return error.InvalidEnvelope;
    return frame.items;
}

pub const Client = struct {
    encoder: Encoder,
    decoder: Decoder,
    state: enum { awaiting_greeting, negotiating, ready, closed } = .awaiting_greeting,
    last_id: u64 = 0,

    pub fn init(reader: *Reader, writer: *Writer) Client {
        return .{ .encoder = .init(writer), .decoder = .init(reader) };
    }

    pub const SendError = Encoder.Error || error{
        SessionClosed,
        GreetingRequired,
        CapabilitiesRequired,
        AlreadyNegotiated,
        CommandPending,
        RequestIdExhausted,
    };

    pub fn send(self: *Client, comptime command: Command, args: Args(command)) SendError!u64 {
        switch (self.state) {
            .closed => return error.SessionClosed,
            .awaiting_greeting => return error.GreetingRequired,
            .negotiating => {
                if (command != .qmp_capabilities) return error.CapabilitiesRequired;
            },
            .ready => {
                if (command == .qmp_capabilities) return error.AlreadyNegotiated;
            },
        }
        if (self.decoder.expected != null) return error.CommandPending;
        if (command == .qmp_capabilities) {
            if (args.enable) |enabled| {
                if (enabled.len != 0) return error.InvalidArguments;
            }
        }
        const id = std.math.add(u64, self.last_id, 1) catch return error.RequestIdExhausted;
        self.encoder.send(command, args, id) catch |err| {
            if (err == error.WriteFailed) self.state = .closed;
            return err;
        };
        self.last_id = id;
        self.decoder.expectReply(command, id) catch unreachable;
        return id;
    }

    pub const ReadError = Decoder.Error || error{ SessionClosed, UnexpectedMessage };

    pub fn read(self: *Client, allocator: Allocator) ReadError!ParsedMessage {
        if (self.state == .closed) return error.SessionClosed;
        while (true) {
            var parsed = self.decoder.read(allocator) catch |err| {
                self.state = .closed;
                return err;
            };
            switch (parsed.value) {
                .greeting => {
                    if (self.state != .awaiting_greeting) return self.unexpected(&parsed);
                    self.state = .negotiating;
                    return parsed;
                },
                .event => {
                    if (self.state != .ready) return self.unexpected(&parsed);
                    return parsed;
                },
                .reply => |reply| {
                    if (self.state == .awaiting_greeting) return self.unexpected(&parsed);
                    if (reply.command) |command| {
                        if (command == .qmp_capabilities and reply.result == .success) self.state = .ready;
                        return parsed;
                    }
                    if (reply.id_json == null and reply.result == .failure) {
                        if (self.decoder.expected != null) self.state = .closed;
                        return parsed;
                    }
                    parsed.deinit();
                },
            }
        }
    }

    fn unexpected(self: *Client, parsed: *ParsedMessage) error{UnexpectedMessage} {
        parsed.deinit();
        self.state = .closed;
        return error.UnexpectedMessage;
    }
};
