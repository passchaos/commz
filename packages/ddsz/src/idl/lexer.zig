//! Lexer for the OMG IDL 4.2 subset used by DDS topic types.
//!
//! The lexer keeps the source slices in the token text so the parser can
//! report precise locations. Preprocessor directives are handled here: an
//! `#include` becomes an `include` token (the parser decides whether to load
//! the file), every other directive is skipped line-wise.

const std = @import("std");

pub const Error = error{
    UnexpectedCharacter,
    UnterminatedComment,
    UnterminatedString,
    InvalidEscape,
    InvalidNumber,
    OutOfMemory,
};

pub const Kind = enum {
    identifier,
    integer,
    float,
    string,
    character,
    at,
    l_brace,
    r_brace,
    l_paren,
    r_paren,
    l_bracket,
    r_bracket,
    l_angle,
    r_angle,
    semicolon,
    colon,
    comma,
    equal,
    plus,
    minus,
    star,
    slash,
    percent,
    tilde,
    amp,
    pipe,
    caret,
    shift_left,
    shift_right,
    scope,
    include,
    eof,
};

pub const Token = struct {
    kind: Kind,
    /// Raw source text. For `string` and `character` tokens this excludes the
    /// surrounding quotes; escapes are preserved (use `unescape`).
    text: []const u8,
    line: u32,
    column: u32,
    /// Parsed value for `integer` tokens.
    int_value: i128 = 0,
    /// Parsed value for `float` tokens.
    float_value: f64 = 0,
    /// True for `#include <...>` (system include search path).
    system: bool = false,
};

/// Decode the escape sequences of an IDL string or character literal.
pub fn unescape(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var index: usize = 0;
    while (index < raw.len) {
        const c = raw[index];
        if (c != '\\') {
            try out.append(gpa, c);
            index += 1;
            continue;
        }
        index += 1;
        if (index >= raw.len) return error.InvalidEscape;
        const escape = raw[index];
        index += 1;
        switch (escape) {
            'n' => try out.append(gpa, '\n'),
            't' => try out.append(gpa, '\t'),
            'r' => try out.append(gpa, '\r'),
            'v' => try out.append(gpa, 0x0b),
            'b' => try out.append(gpa, 0x08),
            'f' => try out.append(gpa, 0x0c),
            'a' => try out.append(gpa, 0x07),
            '\\', '\'', '"', '?' => try out.append(gpa, escape),
            'x' => {
                if (index + 2 > raw.len) return error.InvalidEscape;
                const value = std.fmt.parseInt(u8, raw[index .. index + 2], 16) catch return error.InvalidEscape;
                try out.append(gpa, value);
                index += 2;
            },
            '0'...'7' => {
                var value: u16 = escape - '0';
                var digits: usize = 1;
                while (digits < 3 and index < raw.len and raw[index] >= '0' and raw[index] <= '7') : (digits += 1) {
                    value = value * 8 + (raw[index] - '0');
                    index += 1;
                }
                if (value > 255) return error.InvalidEscape;
                try out.append(gpa, @intCast(value));
            },
            else => return error.InvalidEscape,
        }
    }
    return out.toOwnedSlice(gpa);
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentContinue(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isHexDigit(c: u8) bool {
    return std.ascii.isHex(c);
}

pub const Lexer = struct {
    gpa: std.mem.Allocator,
    source: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    column: u32 = 1,
    at_line_start: bool = true,

    pub fn init(gpa: std.mem.Allocator, source: []const u8) Lexer {
        return .{ .gpa = gpa, .source = source };
    }

    fn peek(self: *const Lexer) ?u8 {
        return if (self.pos < self.source.len) self.source[self.pos] else null;
    }

    fn peekAt(self: *const Lexer, offset: usize) ?u8 {
        const at = self.pos + offset;
        return if (at < self.source.len) self.source[at] else null;
    }

    fn advance(self: *Lexer) void {
        if (self.pos >= self.source.len) return;
        const c = self.source[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.column = 1;
            self.at_line_start = true;
        } else {
            self.column += 1;
        }
    }

    fn tokenize(self: *Lexer) ![]Token {
        var tokens: std.ArrayList(Token) = .empty;
        errdefer tokens.deinit(self.gpa);
        while (true) {
            try self.skipTrivia();
            const start_line = self.line;
            const start_column = self.column;
            const start = self.pos;
            const c = self.peek() orelse {
                try tokens.append(self.gpa, .{
                    .kind = .eof,
                    .text = "",
                    .line = start_line,
                    .column = start_column,
                });
                break;
            };
            if (c == '#') {
                if (try self.directive()) |token| {
                    try tokens.append(self.gpa, .{
                        .kind = .include,
                        .text = token.path,
                        .line = start_line,
                        .column = start_column,
                        .system = token.system,
                    });
                }
                continue;
            }
            self.at_line_start = false;
            if (isIdentStart(c)) {
                self.advance();
                while (self.peek()) |next| {
                    if (!isIdentContinue(next)) break;
                    self.advance();
                }
                try tokens.append(self.gpa, .{
                    .kind = .identifier,
                    .text = self.source[start..self.pos],
                    .line = start_line,
                    .column = start_column,
                });
                continue;
            }
            if (std.ascii.isDigit(c) or (c == '.' and if (self.peekAt(1)) |next| std.ascii.isDigit(next) else false)) {
                const token = try self.number(start, start_line, start_column);
                try tokens.append(self.gpa, token);
                continue;
            }
            switch (c) {
                '"' => {
                    self.advance();
                    const body_start = self.pos;
                    while (true) {
                        const next = self.peek() orelse return error.UnterminatedString;
                        if (next == '\n') return error.UnterminatedString;
                        if (next == '\\') {
                            self.advance();
                            if (self.peek() == null) return error.UnterminatedString;
                            self.advance();
                            continue;
                        }
                        if (next == '"') break;
                        self.advance();
                    }
                    const body = self.source[body_start..self.pos];
                    self.advance(); // closing quote
                    try tokens.append(self.gpa, .{
                        .kind = .string,
                        .text = body,
                        .line = start_line,
                        .column = start_column,
                    });
                },
                '\'' => {
                    self.advance();
                    const body_start = self.pos;
                    while (true) {
                        const next = self.peek() orelse return error.UnterminatedString;
                        if (next == '\n') return error.UnterminatedString;
                        if (next == '\\') {
                            self.advance();
                            if (self.peek() == null) return error.UnterminatedString;
                            self.advance();
                            continue;
                        }
                        if (next == '\'') break;
                        self.advance();
                    }
                    const body = self.source[body_start..self.pos];
                    self.advance();
                    try tokens.append(self.gpa, .{
                        .kind = .character,
                        .text = body,
                        .line = start_line,
                        .column = start_column,
                    });
                },
                '@' => {
                    self.advance();
                    try self.simple(&tokens, .at, start_line, start_column);
                },
                '{' => {
                    self.advance();
                    try self.simple(&tokens, .l_brace, start_line, start_column);
                },
                '}' => {
                    self.advance();
                    try self.simple(&tokens, .r_brace, start_line, start_column);
                },
                '(' => {
                    self.advance();
                    try self.simple(&tokens, .l_paren, start_line, start_column);
                },
                ')' => {
                    self.advance();
                    try self.simple(&tokens, .r_paren, start_line, start_column);
                },
                '[' => {
                    self.advance();
                    try self.simple(&tokens, .l_bracket, start_line, start_column);
                },
                ']' => {
                    self.advance();
                    try self.simple(&tokens, .r_bracket, start_line, start_column);
                },
                '<' => {
                    self.advance();
                    if (self.peek() == '<') {
                        self.advance();
                        try self.simple(&tokens, .shift_left, start_line, start_column);
                    } else {
                        try self.simple(&tokens, .l_angle, start_line, start_column);
                    }
                },
                '>' => {
                    self.advance();
                    if (self.peek() == '>') {
                        self.advance();
                        try self.simple(&tokens, .shift_right, start_line, start_column);
                    } else {
                        try self.simple(&tokens, .r_angle, start_line, start_column);
                    }
                },
                ';' => {
                    self.advance();
                    try self.simple(&tokens, .semicolon, start_line, start_column);
                },
                ':' => {
                    self.advance();
                    if (self.peek() == ':') {
                        self.advance();
                        try self.simple(&tokens, .scope, start_line, start_column);
                    } else {
                        try self.simple(&tokens, .colon, start_line, start_column);
                    }
                },
                ',' => {
                    self.advance();
                    try self.simple(&tokens, .comma, start_line, start_column);
                },
                '=' => {
                    self.advance();
                    try self.simple(&tokens, .equal, start_line, start_column);
                },
                '+' => {
                    self.advance();
                    try self.simple(&tokens, .plus, start_line, start_column);
                },
                '-' => {
                    self.advance();
                    try self.simple(&tokens, .minus, start_line, start_column);
                },
                '*' => {
                    self.advance();
                    try self.simple(&tokens, .star, start_line, start_column);
                },
                '/' => {
                    self.advance();
                    try self.simple(&tokens, .slash, start_line, start_column);
                },
                '%' => {
                    self.advance();
                    try self.simple(&tokens, .percent, start_line, start_column);
                },
                '~' => {
                    self.advance();
                    try self.simple(&tokens, .tilde, start_line, start_column);
                },
                '&' => {
                    self.advance();
                    try self.simple(&tokens, .amp, start_line, start_column);
                },
                '|' => {
                    self.advance();
                    try self.simple(&tokens, .pipe, start_line, start_column);
                },
                '^' => {
                    self.advance();
                    try self.simple(&tokens, .caret, start_line, start_column);
                },
                else => return error.UnexpectedCharacter,
            }
        }
        return tokens.toOwnedSlice(self.gpa);
    }

    fn simple(self: *Lexer, tokens: *std.ArrayList(Token), kind: Kind, line: u32, column: u32) !void {
        try tokens.append(self.gpa, .{
            .kind = kind,
            .text = "",
            .line = line,
            .column = column,
        });
    }

    fn skipTrivia(self: *Lexer) !void {
        while (true) {
            const c = self.peek() orelse return;
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.advance();
                continue;
            }
            if (c == '/' and self.peekAt(1) == '/') {
                while (self.peek()) |next| {
                    if (next == '\n') break;
                    self.advance();
                }
                continue;
            }
            if (c == '/' and self.peekAt(1) == '*') {
                self.advance();
                self.advance();
                while (true) {
                    const next = self.peek() orelse return error.UnterminatedComment;
                    if (next == '*' and self.peekAt(1) == '/') {
                        self.advance();
                        self.advance();
                        break;
                    }
                    self.advance();
                }
                continue;
            }
            return;
        }
    }

    const Directive = struct { path: []const u8, system: bool };

    fn directive(self: *Lexer) !?Directive {
        std.debug.assert(self.peek() == '#');
        self.advance();
        self.skipHorizontalSpace();
        const name_start = self.pos;
        while (self.peek()) |c| {
            if (!isIdentContinue(c)) break;
            self.advance();
        }
        const name = self.source[name_start..self.pos];
        if (!std.mem.eql(u8, name, "include")) {
            self.skipLine();
            return null;
        }
        self.skipHorizontalSpace();
        const opener = self.peek() orelse return error.InvalidNumber;
        var system = false;
        var closer: u8 = '"';
        switch (opener) {
            '"' => {},
            '<' => {
                system = true;
                closer = '>';
            },
            else => return error.UnexpectedCharacter,
        }
        self.advance();
        const path_start = self.pos;
        while (self.peek()) |c| {
            if (c == closer) break;
            if (c == '\n') return error.UnexpectedCharacter;
            self.advance();
        }
        if (self.peek() == null) return error.UnexpectedCharacter;
        const path = self.source[path_start..self.pos];
        self.advance();
        self.skipLine();
        return .{ .path = path, .system = system };
    }

    fn skipHorizontalSpace(self: *Lexer) void {
        while (self.peek()) |c| {
            if (c != ' ' and c != '\t' and c != '\r') break;
            self.advance();
        }
    }

    fn skipLine(self: *Lexer) void {
        while (self.peek()) |c| {
            if (c == '\n') break;
            self.advance();
        }
    }

    fn number(self: *Lexer, start: usize, line: u32, column: u32) !Token {
        const first = self.peek().?;
        if (first == '0' and (self.peekAt(1) == 'x' or self.peekAt(1) == 'X')) {
            self.advance();
            self.advance();
            const digits_start = self.pos;
            while (self.peek()) |c| {
                if (!isHexDigit(c)) break;
                self.advance();
            }
            if (self.pos == digits_start) return error.InvalidNumber;
            const text = self.source[start..self.pos];
            const value = std.fmt.parseInt(i128, text[2..], 16) catch return error.InvalidNumber;
            return .{ .kind = .integer, .text = text, .line = line, .column = column, .int_value = value };
        }
        var saw_dot = false;
        var saw_exp = false;
        while (self.peek()) |c| {
            if (std.ascii.isDigit(c)) {
                self.advance();
                continue;
            }
            if (c == '.' and !saw_dot and !saw_exp) {
                saw_dot = true;
                self.advance();
                continue;
            }
            if ((c == 'e' or c == 'E') and !saw_exp) {
                saw_exp = true;
                self.advance();
                if (self.peek()) |sign| {
                    if (sign == '+' or sign == '-') self.advance();
                }
                continue;
            }
            break;
        }
        const text = self.source[start..self.pos];
        if (saw_dot or saw_exp) {
            const value = std.fmt.parseFloat(f64, text) catch return error.InvalidNumber;
            return .{ .kind = .float, .text = text, .line = line, .column = column, .float_value = value };
        }
        const base: u8 = if (text.len > 1 and text[0] == '0') 8 else 10;
        const value = std.fmt.parseInt(i128, text, base) catch return error.InvalidNumber;
        return .{ .kind = .integer, .text = text, .line = line, .column = column, .int_value = value };
    }
};

pub fn tokenize(gpa: std.mem.Allocator, source: []const u8) ![]Token {
    var lexer = Lexer.init(gpa, source);
    return lexer.tokenize();
}

test "lexer covers modules, annotations, literals and comments" {
    const source =
        \\// leading comment
        \\#include "common.idl"
        \\module demo {
        \\  @appendable struct Sample {
        \\    @key long id; /* block
        \\    comment */
        \\    string<16> name;
        \\    sequence<long, 8> values;
        \\    float ratio = 1.5e-3;
        \\  };
        \\  const string DEFAULT_NAME = "sample";
        \\};
    ;
    const tokens = try tokenize(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);

    try std.testing.expectEqual(Kind.include, tokens[0].kind);
    try std.testing.expectEqualStrings("common.idl", tokens[0].text);
    try std.testing.expectEqual(Kind.identifier, tokens[1].kind);
    try std.testing.expectEqualStrings("module", tokens[1].text);
    try std.testing.expectEqual(Kind.at, tokens[4].kind);
    try std.testing.expectEqualStrings("appendable", tokens[5].text);

    var saw_float = false;
    var saw_string = false;
    var saw_character = false;
    for (tokens) |token| {
        switch (token.kind) {
            .float => {
                saw_float = true;
                try std.testing.expectApproxEqAbs(@as(f64, 1.5e-3), token.float_value, 1e-12);
            },
            .string => saw_string = true,
            .character => saw_character = true,
            else => {},
        }
    }
    try std.testing.expect(saw_float);
    try std.testing.expect(saw_string);
    try std.testing.expect(!saw_character);
}

test "lexer parses integer bases and shift operators" {
    const tokens = try tokenize(std.testing.allocator, "0x10 010 42 1 << 2 >> 1");
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(@as(i128, 16), tokens[0].int_value);
    try std.testing.expectEqual(@as(i128, 8), tokens[1].int_value);
    try std.testing.expectEqual(@as(i128, 42), tokens[2].int_value);
    try std.testing.expectEqual(Kind.shift_left, tokens[4].kind);
    try std.testing.expectEqual(Kind.shift_right, tokens[6].kind);
}

test "lexer reports unterminated constructs" {
    try std.testing.expectError(error.UnterminatedComment, tokenize(std.testing.allocator, "/* nope"));
    try std.testing.expectError(error.UnterminatedString, tokenize(std.testing.allocator, "\"nope"));
    try std.testing.expectError(error.UnexpectedCharacter, tokenize(std.testing.allocator, "module x { $ };"));
}

test "unescape decodes IDL escapes" {
    const decoded = try unescape(std.testing.allocator, "a\\n\\t\\x41\\101\\\"");
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("a\n\tAA\"", decoded);
}
