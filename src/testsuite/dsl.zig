//! Parser for line-oriented testsuite scripts. Statements keep their source
//! location so the runner can report execution errors against the script.

const std = @import("std");
const duration = @import("duration.zig");

pub const Location = struct {
    line: usize = 1,
    column: usize = 1,
};

pub const Button = enum { left, middle, right };

pub const Delta = struct {
    x: i32,
    y: i32,
};

pub const TypeInput = union(enum) {
    text: []const u8,
    key: []const u8,
};

pub const Statement = struct {
    location: Location,
    action: Action,
};

pub const Action = union(enum) {
    delay: duration.Duration,
    wait_console: []const u8,
    repeat: struct {
        count: u32,
        body: []const Statement,
    },

    move: struct {
        delta: Delta,
        duration: duration.Duration,
    },
    button: struct {
        button: Button,
        down: bool,
    },
    scroll: Delta,
    keymap: []const u8,
    type_text: []const TypeInput,
    lua_load: []const u8,
    lua_call: Lua_Call,

    screenshot: []const u8,
    assert_console: []const u8,
    barrier,
};

/// A global Lua function name and its string arguments.
pub const Lua_Call = struct {
    name: []const u8,
    args: []const []const u8,
};

/// Reports whether the test needs a Lua state, including in nested blocks.
pub fn uses_lua(statements: []const Statement) bool {
    for (statements) |statement| {
        switch (statement.action) {
            .lua_load, .lua_call => return true,
            .repeat => |block| {
                if (uses_lua(block.body))
                    return true;
            },
            else => {},
        }
    }
    return false;
}

const Command = enum {
    wait,
    repeat,
    mouse,
    keymap,
    type,
    @"lua-load",
    @"lua-call",
    screenshot,
    assert,
    barrier,
};

const mouse_buttons = std.StaticStringMap(Button).initComptime(.{
    .{ "left", .left },
    .{ "lmb", .left },
    .{ "middle", .middle },
    .{ "mmb", .middle },
    .{ "right", .right },
    .{ "rmb", .right },
});

const Token = struct {
    kind: enum { word, string, comma, left_brace, right_brace, newline, eof },
    bytes: []const u8 = "",
    location: Location,

    // A closing brace can end the last statement of an inline repeat block.
    fn ends_statement(self: Token) bool {
        return switch (self.kind) {
            .newline, .right_brace, .eof => true,
            else => false,
        };
    }
};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    error_location: Location = .{},

    offset: usize = 0,
    location: Location = .{},
    lookahead: ?Token = null,
    split_commas: bool = false,

    /// Statements borrow bare words from source and allocate decoded strings
    /// and blocks. Use an arena to keep them all alive until the run ends.
    pub fn parse(self: *Parser) ![]const Statement {
        return self.parse_block(0);
    }

    fn parse_block(self: *Parser, depth: usize) anyerror![]const Statement {
        var statements: std.ArrayList(Statement) = .empty;

        while (true) {
            const next = try self.peek();
            switch (next.kind) {
                .newline => {
                    _ = try self.take();
                    continue;
                },
                .eof => {
                    if (depth != 0) {
                        return error.UnclosedRepeat;
                    }
                    return statements.items;
                },
                .right_brace => {
                    if (depth == 0) {
                        return error.UnexpectedBrace;
                    }
                    _ = try self.take();
                    return statements.items;
                },
                else => {},
            }

            const statement = try self.parse_statement(depth);
            try statements.append(self.allocator, statement);
        }
    }

    fn parse_statement(self: *Parser, depth: usize) !Statement {
        const name = try self.word();
        const command = std.meta.stringToEnum(Command, name.bytes) orelse return error.UnknownCommand;
        const action = try self.parse_action(command, depth);

        // Check every command before returning it. Peeking here records the
        // location of the first unexpected argument for the diagnostic.
        const next = try self.peek();
        if (!next.ends_statement()) {
            return error.ExpectedEndOfStatement;
        }

        return .{ .location = name.location, .action = action };
    }

    fn parse_action(self: *Parser, command: Command, depth: usize) !Action {
        return switch (command) {
            .wait => self.parse_wait(),
            .repeat => self.parse_repeat(depth),
            .mouse => self.parse_mouse(),
            .keymap => .{ .keymap = (try self.word()).bytes },
            .type => .{ .type_text = try self.parse_type_inputs() },
            .@"lua-load" => .{ .lua_load = try self.parse_lua_path() },
            .@"lua-call" => .{ .lua_call = try self.parse_lua_call() },
            .screenshot => self.parse_screenshot(),
            .assert => self.parse_assertion(),
            .barrier => .barrier,
        };
    }

    fn parse_wait(self: *Parser) !Action {
        const arg = try self.take();

        return switch (arg.kind) {
            .word => .{ .delay = try duration.Duration.parse(arg.bytes) },
            .string => .{ .wait_console = try nonempty(arg.bytes) },
            else => error.ExpectedDurationOrText,
        };
    }

    fn parse_repeat(self: *Parser, depth: usize) !Action {
        const count = try unsigned(u32, (try self.word()).bytes);
        const open = try self.take();

        if (open.kind != .left_brace) {
            return error.ExpectedOpenBrace;
        }
        if (depth == 64) {
            return error.RepeatNestingTooDeep;
        }

        const body = try self.parse_block(depth + 1);
        return .{ .repeat = .{ .count = count, .body = body } };
    }

    fn parse_mouse(self: *Parser) !Action {
        const subcommand = (try self.word()).bytes;

        if (eql(subcommand, "move")) {
            const x = try self.integer();
            const y = try self.integer();
            const time = try self.word();
            const travel_time = try duration.Duration.parse(time.bytes);

            return .{ .move = .{ .delta = .{ .x = x, .y = y }, .duration = travel_time } };
        }

        if (eql(subcommand, "scroll")) {
            const first = try self.integer();

            // A single wheel distance is vertical. The two-axis form is X, Y.
            const next = try self.peek();
            if (next.ends_statement()) {
                return .{ .scroll = .{ .x = 0, .y = first } };
            }

            const y = try self.integer();
            return .{ .scroll = .{ .x = first, .y = y } };
        }

        const button = mouse_buttons.get(subcommand) orelse return error.UnknownMouseAction;
        const state = (try self.word()).bytes;

        if (!eql(state, "down") and !eql(state, "up")) {
            return error.ExpectedButtonState;
        }

        return .{ .button = .{ .button = button, .down = eql(state, "down") } };
    }

    fn parse_type_inputs(self: *Parser) ![]const TypeInput {
        // Commas separate input arguments here and can occur in unquoted
        // words elsewhere, for example in screenshot filenames.
        self.split_commas = true;
        defer self.split_commas = false;

        var inputs: std.ArrayList(TypeInput) = .empty;
        errdefer inputs.deinit(self.allocator);

        while (true) {
            const token = try self.take();
            const input: TypeInput = switch (token.kind) {
                .string => .{ .text = token.bytes },
                .word => .{ .key = token.bytes },
                else => return error.ExpectedTypeInput,
            };
            try inputs.append(self.allocator, input);

            const next = try self.peek();
            if (next.ends_statement()) {
                return inputs.items;
            }
            if (next.kind == .comma) {
                _ = try self.take();
            }
        }
    }

    fn parse_screenshot(self: *Parser) !Action {
        const path = try self.take();

        if (path.kind != .word and path.kind != .string) {
            return error.ExpectedPath;
        }

        try validate_path(path.bytes);
        return .{ .screenshot = path.bytes };
    }

    fn parse_lua_path(self: *Parser) ![]const u8 {
        const path = try self.take();
        if ((path.kind != .word and path.kind != .string) or path.bytes.len == 0 or std.mem.indexOfScalar(u8, path.bytes, 0) != null)
            return error.ExpectedPath;
        return path.bytes;
    }

    fn parse_lua_call(self: *Parser) !Lua_Call {
        const name = (try self.word()).bytes;
        var args: std.ArrayList([]const u8) = .empty;
        errdefer args.deinit(self.allocator);
        while (!(try self.peek()).ends_statement()) {
            const arg = try self.take();
            if (arg.kind != .word and arg.kind != .string)
                return error.ExpectedLuaArgument;
            try args.append(self.allocator, arg.bytes);
        }
        return .{ .name = name, .args = args.items };
    }

    fn parse_assertion(self: *Parser) !Action {
        const target = try self.word();
        if (!eql(target.bytes, "console")) {
            return error.ExpectedConsole;
        }

        return .{ .assert_console = try nonempty(try self.string()) };
    }

    fn word(self: *Parser) !Token {
        const token = try self.take();

        if (token.kind != .word) {
            return error.ExpectedWord;
        }

        return token;
    }

    fn string(self: *Parser) ![]const u8 {
        const token = try self.take();

        if (token.kind != .string) {
            return error.ExpectedString;
        }

        return token.bytes;
    }

    fn integer(self: *Parser) !i32 {
        const bytes = (try self.word()).bytes;
        const digits = if (bytes[0] == '-' or bytes[0] == '+')
            bytes[1..]
        else
            bytes;

        if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null) {
            return error.InvalidInteger;
        }

        return std.fmt.parseInt(i32, bytes, 10) catch error.InvalidInteger;
    }

    // Keep the diagnostic on the token being inspected, including lookahead.
    fn peek(self: *Parser) !Token {
        if (self.lookahead == null) {
            self.lookahead = try self.lex();
        }

        const token = self.lookahead.?;
        self.error_location = token.location;
        return token;
    }

    fn take(self: *Parser) !Token {
        const token = try self.peek();
        self.lookahead = null;
        return token;
    }

    fn advance(self: *Parser) u8 {
        const byte = self.source[self.offset];
        self.offset += 1;

        if (byte == '\n') {
            self.location.line += 1;
            self.location.column = 1;
        } else {
            self.location.column += 1;
        }

        return byte;
    }

    fn lex(self: *Parser) !Token {
        self.skip_trivia();

        const here = self.location;
        self.error_location = here;

        if (self.offset == self.source.len) {
            return .{ .kind = .eof, .location = here };
        }

        const start = self.offset;
        const byte = self.advance();

        if (self.split_commas and byte == ',') {
            return .{ .kind = .comma, .location = here };
        }

        return switch (byte) {
            '\n' => .{ .kind = .newline, .location = here },
            '{' => .{ .kind = .left_brace, .location = here },
            '}' => .{ .kind = .right_brace, .location = here },
            '"' => .{ .kind = .string, .location = here, .bytes = try self.lex_string() },
            else => .{ .kind = .word, .location = here, .bytes = self.lex_word(start) },
        };
    }

    // Leave the newline after a comment for the parser's end-of-line check.
    fn skip_trivia(self: *Parser) void {
        while (self.offset < self.source.len) {
            switch (self.source[self.offset]) {
                ' ', '\r', '\t' => _ = self.advance(),
                '#' => {
                    while (self.offset < self.source.len and self.source[self.offset] != '\n') {
                        _ = self.advance();
                    }
                },
                else => break,
            }
        }
    }

    fn lex_word(self: *Parser, start: usize) []const u8 {
        const delimiters: []const u8 = if (self.split_commas)
            " \t\r\n{}#\","
        else
            " \t\r\n{}#\"";

        while (self.offset < self.source.len) {
            if (std.mem.indexOfScalar(u8, delimiters, self.source[self.offset]) != null) {
                break;
            }
            _ = self.advance();
        }

        return self.source[start..self.offset];
    }

    fn lex_string(self: *Parser) ![]const u8 {
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(self.allocator);

        while (self.offset < self.source.len) {
            const char = self.advance();

            if (char == '"') {
                if (!std.unicode.utf8ValidateSlice(bytes.items)) {
                    return error.InvalidUtf8;
                }
                return bytes.items;
            }
            if (char == '\n' or char == '\r') {
                return error.UnclosedString;
            }

            const value = try switch (char) {
                '\\' => self.read_escape(),
                else => char,
            };
            try bytes.append(self.allocator, value);
        }

        return error.UnclosedString;
    }

    fn read_escape(self: *Parser) !u8 {
        if (self.offset == self.source.len) {
            return error.UnclosedString;
        }

        return switch (self.advance()) {
            '"' => '"',
            '\\' => '\\',
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => error.UnknownEscape,
        };
    }
};

fn unsigned(comptime T: type, text: []const u8) !T {
    if (text.len == 0 or std.mem.indexOfNone(u8, text, "0123456789") != null) {
        return error.InvalidInteger;
    }

    return std.fmt.parseInt(T, text, 10) catch error.InvalidInteger;
}

fn nonempty(text: []const u8) ![]const u8 {
    if (text.len == 0) {
        return error.EmptyConsolePattern;
    }

    return text;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn validate_path(path: []const u8) !void {
    // Output paths are relative to the run directory and share it with the
    // runner's logs and scratch files.
    if (path.len == 0 or std.mem.indexOfAny(u8, path, ":\\\x00") != null) {
        return error.InvalidScreenshotPath;
    }

    var parts = std.mem.splitScalar(u8, path, '/');
    const first = parts.first();
    if (eql(first, "console.log") or eql(first, "qemu.log") or eql(first, ".scratch")) {
        return error.InvalidScreenshotPath;
    }

    if (first.len == 0 or eql(first, ".") or eql(first, "..")) {
        return error.InvalidScreenshotPath;
    }
    while (parts.next()) |part| {
        if (part.len == 0 or eql(part, ".") or eql(part, "..")) {
            return error.InvalidScreenshotPath;
        }
    }
}
