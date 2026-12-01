//! SQL-like filter expressions for content-filtered topics.
//!
//! The supported grammar is a practical DDS SQL subset:
//!
//!   expression := or
//!   or         := and (OR and)*
//!   and        := unary (AND unary)*
//!   unary      := NOT unary | '(' expression ')' | comparison
//!   comparison := identifier op literal
//!               | identifier [NOT] LIKE 'pattern'
//!               | identifier [NOT] BETWEEN literal AND literal
//!   op         := = | == | <> | != | < | <= | > | >=
//!   literal    := integer | float | 'string' | TRUE | FALSE
//!
//! Fields are top-level members of the topic struct. Integers, floats,
//! booleans, enums and string slices are supported; a type mismatch simply
//! evaluates to false.

const std = @import("std");
const cdr = @import("../cdr.zig");
const key_mod = @import("key.zig");

pub const Error = error{ InvalidExpression, UnknownField, UnsupportedType, OutOfMemory };

const CompareOp = enum { eq, ne, lt, le, gt, ge };

const Literal = union(enum) {
    int: i128,
    float: f64,
    string: []const u8,
    boolean: bool,
};

const Comparison = struct {
    field: []const u8,
    op: CompareOp,
    literal: Literal,
};

const Like = struct {
    field: []const u8,
    pattern: []const u8,
    negated: bool = false,
};

const Between = struct {
    field: []const u8,
    low: Literal,
    high: Literal,
    negated: bool = false,
};

const Node = union(enum) {
    bool_literal: bool,
    compare: Comparison,
    like: Like,
    between: Between,
    and_node: struct { lhs: *const Node, rhs: *const Node },
    or_node: struct { lhs: *const Node, rhs: *const Node },
    not_node: *const Node,
};

const TokenKind = enum {
    identifier,
    integer,
    float,
    string,
    lparen,
    rparen,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    and_,
    or_,
    not_,
    like_,
    between_,
    true_,
    false_,
    eof,
};

const Token = struct {
    kind: TokenKind,
    text: []const u8 = "",
    int: i128 = 0,
    float: f64 = 0,
};

const Tokenizer = struct {
    source: []const u8,
    index: usize = 0,

    fn next(self: *Tokenizer) Error!Token {
        self.skipWhitespace();
        if (self.index >= self.source.len) return .{ .kind = .eof };
        const start = self.index;
        const c = self.source[self.index];
        switch (c) {
            '(' => {
                self.index += 1;
                return .{ .kind = .lparen, .text = self.source[start..self.index] };
            },
            ')' => {
                self.index += 1;
                return .{ .kind = .rparen, .text = self.source[start..self.index] };
            },
            '=' => {
                self.index += 1;
                if (self.index < self.source.len and self.source[self.index] == '=') self.index += 1;
                return .{ .kind = .eq, .text = self.source[start..self.index] };
            },
            '!' => {
                if (self.index + 1 < self.source.len and self.source[self.index + 1] == '=') {
                    self.index += 2;
                    return .{ .kind = .ne, .text = self.source[start..self.index] };
                }
                return error.InvalidExpression;
            },
            '<' => {
                self.index += 1;
                if (self.index < self.source.len) {
                    switch (self.source[self.index]) {
                        '=' => {
                            self.index += 1;
                            return .{ .kind = .le, .text = self.source[start..self.index] };
                        },
                        '>' => {
                            self.index += 1;
                            return .{ .kind = .ne, .text = self.source[start..self.index] };
                        },
                        else => {},
                    }
                }
                return .{ .kind = .lt, .text = self.source[start..self.index] };
            },
            '>' => {
                self.index += 1;
                if (self.index < self.source.len and self.source[self.index] == '=') {
                    self.index += 1;
                    return .{ .kind = .ge, .text = self.source[start..self.index] };
                }
                return .{ .kind = .gt, .text = self.source[start..self.index] };
            },
            '\'', '"' => return self.scanString(c),
            '-', '0'...'9' => return self.scanNumber(),
            else => {},
        }
        if (isIdentifierStart(c)) return self.scanIdentifier();
        return error.InvalidExpression;
    }

    fn skipWhitespace(self: *Tokenizer) void {
        while (self.index < self.source.len and std.ascii.isWhitespace(self.source[self.index])) {
            self.index += 1;
        }
    }

    fn scanIdentifier(self: *Tokenizer) Error!Token {
        const start = self.index;
        self.index += 1;
        while (self.index < self.source.len and isIdentifierChar(self.source[self.index])) {
            self.index += 1;
        }
        const text = self.source[start..self.index];
        if (std.ascii.eqlIgnoreCase(text, "AND")) return .{ .kind = .and_, .text = text };
        if (std.ascii.eqlIgnoreCase(text, "OR")) return .{ .kind = .or_, .text = text };
        if (std.ascii.eqlIgnoreCase(text, "NOT")) return .{ .kind = .not_, .text = text };
        if (std.ascii.eqlIgnoreCase(text, "LIKE")) return .{ .kind = .like_, .text = text };
        if (std.ascii.eqlIgnoreCase(text, "BETWEEN")) return .{ .kind = .between_, .text = text };
        if (std.ascii.eqlIgnoreCase(text, "TRUE")) return .{ .kind = .true_, .text = text };
        if (std.ascii.eqlIgnoreCase(text, "FALSE")) return .{ .kind = .false_, .text = text };
        return .{ .kind = .identifier, .text = text };
    }

    fn scanNumber(self: *Tokenizer) Error!Token {
        const start = self.index;
        if (self.source[self.index] == '-') self.index += 1;
        var has_dot = false;
        while (self.index < self.source.len) {
            const c = self.source[self.index];
            if (c >= '0' and c <= '9') {
                self.index += 1;
            } else if (c == '.' and !has_dot) {
                has_dot = true;
                self.index += 1;
            } else {
                break;
            }
        }
        const text = self.source[start..self.index];
        if (text.len == 0 or (text.len == 1 and text[0] == '-')) return error.InvalidExpression;
        if (has_dot) {
            return .{ .kind = .float, .text = text, .float = std.fmt.parseFloat(f64, text) catch return error.InvalidExpression };
        }
        return .{ .kind = .integer, .text = text, .int = std.fmt.parseInt(i128, text, 10) catch return error.InvalidExpression };
    }

    fn scanString(self: *Tokenizer, quote: u8) Error!Token {
        self.index += 1;
        const start = self.index;
        while (self.index < self.source.len and self.source[self.index] != quote) {
            self.index += 1;
        }
        if (self.index >= self.source.len) return error.InvalidExpression;
        const text = self.source[start..self.index];
        self.index += 1;
        return .{ .kind = .string, .text = text };
    }
};

fn isIdentifierStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentifierChar(c: u8) bool {
    return isIdentifierStart(c) or std.ascii.isDigit(c) or c == '.';
}

const Parser = struct {
    tokenizer: Tokenizer,
    current: Token,
    alloc: std.mem.Allocator,

    fn init(source: []const u8, alloc: std.mem.Allocator) Error!Parser {
        var tokenizer = Tokenizer{ .source = source };
        const first = try tokenizer.next();
        return .{ .tokenizer = tokenizer, .current = first, .alloc = alloc };
    }

    fn advance(self: *Parser) Error!void {
        self.current = try self.tokenizer.next();
    }

    fn make(self: *Parser, node: Node) Error!*const Node {
        const ptr = try self.alloc.create(Node);
        ptr.* = node;
        return ptr;
    }

    fn parseExpression(self: *Parser) Error!*const Node {
        return self.parseOr();
    }

    fn parseOr(self: *Parser) Error!*const Node {
        var left = try self.parseAnd();
        while (self.current.kind == .or_) {
            try self.advance();
            const right = try self.parseAnd();
            left = try self.make(.{ .or_node = .{ .lhs = left, .rhs = right } });
        }
        return left;
    }

    fn parseAnd(self: *Parser) Error!*const Node {
        var left = try self.parseUnary();
        while (self.current.kind == .and_) {
            try self.advance();
            const right = try self.parseUnary();
            left = try self.make(.{ .and_node = .{ .lhs = left, .rhs = right } });
        }
        return left;
    }

    fn parseUnary(self: *Parser) Error!*const Node {
        switch (self.current.kind) {
            .not_ => {
                try self.advance();
                const operand = try self.parseUnary();
                return self.make(.{ .not_node = operand });
            },
            .lparen => {
                try self.advance();
                const inner = try self.parseOr();
                if (self.current.kind != .rparen) return error.InvalidExpression;
                try self.advance();
                return inner;
            },
            .true_ => {
                try self.advance();
                return self.make(.{ .bool_literal = true });
            },
            .false_ => {
                try self.advance();
                return self.make(.{ .bool_literal = false });
            },
            .identifier => return self.parseComparison(),
            else => return error.InvalidExpression,
        }
    }

    fn parseLiteral(self: *Parser) Error!Literal {
        const literal: Literal = switch (self.current.kind) {
            .integer => .{ .int = self.current.int },
            .float => .{ .float = self.current.float },
            .string => .{ .string = self.current.text },
            .true_ => .{ .boolean = true },
            .false_ => .{ .boolean = false },
            else => return error.InvalidExpression,
        };
        try self.advance();
        return literal;
    }

    fn parseComparison(self: *Parser) Error!*const Node {
        const field = self.current.text;
        try self.advance();
        var negated = false;
        if (self.current.kind == .not_) {
            negated = true;
            try self.advance();
        }
        if (self.current.kind == .like_) {
            try self.advance();
            const pattern = switch (self.current.kind) {
                .string => self.current.text,
                else => return error.InvalidExpression,
            };
            try self.advance();
            return self.make(.{ .like = .{ .field = field, .pattern = pattern, .negated = negated } });
        }
        if (self.current.kind == .between_) {
            try self.advance();
            const low = try self.parseLiteral();
            if (self.current.kind != .and_) return error.InvalidExpression;
            try self.advance();
            const high = try self.parseLiteral();
            return self.make(.{ .between = .{ .field = field, .low = low, .high = high, .negated = negated } });
        }
        if (negated) return error.InvalidExpression;
        const op = opFromToken(self.current.kind) orelse return error.InvalidExpression;
        try self.advance();
        const literal = try self.parseLiteral();
        return self.make(.{ .compare = .{ .field = field, .op = op, .literal = literal } });
    }

    fn expectEof(self: *Parser) Error!void {
        if (self.current.kind != .eof) return error.InvalidExpression;
    }
};

fn opFromToken(kind: TokenKind) ?CompareOp {
    return switch (kind) {
        .eq => .eq,
        .ne => .ne,
        .lt => .lt,
        .le => .le,
        .gt => .gt,
        .ge => .ge,
        else => null,
    };
}

fn fieldExists(comptime T: type, name: []const u8) bool {
    inline for (std.meta.fields(T)) |field| {
        if (std.mem.eql(u8, field.name, name)) return true;
    }
    return false;
}

fn validate(comptime T: type, node: *const Node) Error!void {
    switch (node.*) {
        .compare => |comparison| {
            if (!fieldExists(T, comparison.field)) return error.UnknownField;
        },
        .like => |predicate| {
            if (!fieldExists(T, predicate.field)) return error.UnknownField;
        },
        .between => |predicate| {
            if (!fieldExists(T, predicate.field)) return error.UnknownField;
        },
        .and_node => |pair| {
            try validate(T, pair.lhs);
            try validate(T, pair.rhs);
        },
        .or_node => |pair| {
            try validate(T, pair.lhs);
            try validate(T, pair.rhs);
        },
        .not_node => |operand| try validate(T, operand),
        .bool_literal => {},
    }
}

fn eval(comptime T: type, node: *const Node, value: T) bool {
    return switch (node.*) {
        .bool_literal => |flag| flag,
        .not_node => |operand| !eval(T, operand, value),
        .and_node => |pair| eval(T, pair.lhs, value) and eval(T, pair.rhs, value),
        .or_node => |pair| eval(T, pair.lhs, value) or eval(T, pair.rhs, value),
        .compare => |comparison| compareField(T, comparison, value),
        .like => |predicate| likeField(T, predicate, value),
        .between => |predicate| betweenField(T, predicate, value),
    };
}

fn compareField(comptime T: type, comparison: Comparison, value: T) bool {
    inline for (std.meta.fields(T)) |field| {
        if (std.mem.eql(u8, field.name, comparison.field)) {
            return compareTyped(field.type, @field(value, field.name), comparison.op, comparison.literal);
        }
    }
    return false;
}

fn compareOrdered(comptime V: type, a: V, op: CompareOp, b: V) bool {
    return switch (op) {
        .eq => a == b,
        .ne => a != b,
        .lt => a < b,
        .le => a <= b,
        .gt => a > b,
        .ge => a >= b,
    };
}

fn compareStrings(a: []const u8, op: CompareOp, b: []const u8) bool {
    return switch (op) {
        .eq => std.mem.eql(u8, a, b),
        .ne => !std.mem.eql(u8, a, b),
        .lt => std.mem.order(u8, a, b) == .lt,
        .le => std.mem.order(u8, a, b) != .gt,
        .gt => std.mem.order(u8, a, b) == .gt,
        .ge => std.mem.order(u8, a, b) != .lt,
    };
}

/// SQL LIKE matching: `%` matches any sequence, `_` matches one byte.
fn likeMatch(text: []const u8, pattern: []const u8) bool {
    var t: usize = 0;
    var p: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '_' or pattern[p] == text[t])) {
            t += 1;
            p += 1;
        } else if (p < pattern.len and pattern[p] == '%') {
            star = p;
            p += 1;
            resume_at = t;
        } else if (star) |s| {
            p = s + 1;
            resume_at += 1;
            t = resume_at;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '%') p += 1;
    return p == pattern.len;
}

fn stringField(comptime FT: type, actual: FT) ?[]const u8 {
    return switch (@typeInfo(FT)) {
        .pointer => |pointer| if (pointer.size == .slice and pointer.child == u8) actual else null,
        .array => |array| if (array.child == u8) actual[0..] else null,
        .@"struct" => if (comptime @hasDecl(FT, "xtypes_string_bound") and !@hasDecl(FT, "xtypes_string_wide"))
            actual.value
        else
            null,
        else => null,
    };
}

fn likeField(comptime T: type, predicate: Like, value: T) bool {
    inline for (std.meta.fields(T)) |field| {
        if (std.mem.eql(u8, field.name, predicate.field)) {
            const text = stringField(field.type, @field(value, field.name)) orelse return false;
            return likeMatch(text, predicate.pattern) != predicate.negated;
        }
    }
    return false;
}

fn betweenField(comptime T: type, predicate: Between, value: T) bool {
    inline for (std.meta.fields(T)) |field| {
        if (std.mem.eql(u8, field.name, predicate.field)) {
            const inside = compareTyped(field.type, @field(value, field.name), .ge, predicate.low) and
                compareTyped(field.type, @field(value, field.name), .le, predicate.high);
            return inside != predicate.negated;
        }
    }
    return false;
}

fn compareTyped(comptime FT: type, actual: FT, op: CompareOp, literal: Literal) bool {
    switch (@typeInfo(FT)) {
        .int => {
            const expected = switch (literal) {
                .int => |v| v,
                else => return false,
            };
            return compareOrdered(i128, @as(i128, actual), op, expected);
        },
        .@"enum" => {
            const expected = switch (literal) {
                .int => |v| v,
                else => return false,
            };
            return compareOrdered(i128, @as(i128, @intFromEnum(actual)), op, expected);
        },
        .float => {
            const expected = switch (literal) {
                .float => |v| v,
                .int => |v| @as(f64, @floatFromInt(v)),
                else => return false,
            };
            return compareOrdered(f64, @as(f64, @floatCast(actual)), op, expected);
        },
        .bool => {
            const expected = switch (literal) {
                .boolean => |v| v,
                else => return false,
            };
            return switch (op) {
                .eq => actual == expected,
                .ne => actual != expected,
                else => false,
            };
        },
        .pointer => |pointer| {
            if (pointer.size != .slice or pointer.child != u8) return false;
            const expected = switch (literal) {
                .string => |v| v,
                else => return false,
            };
            return compareStrings(actual, op, expected);
        },
        .array => |array| {
            if (array.child != u8) return false;
            const expected = switch (literal) {
                .string => |v| v,
                else => return false,
            };
            return compareStrings(actual[0..], op, expected);
        },
        .@"struct" => {
            if (comptime @hasDecl(FT, "xtypes_string_bound") and !@hasDecl(FT, "xtypes_string_wide")) {
                const expected = switch (literal) {
                    .string => |v| v,
                    else => return false,
                };
                return compareStrings(actual.value, op, expected);
            }
            return false;
        },
        else => return false,
    }
}

/// Substitute `%0`..`%9` with the supplied DDS expression parameters.
/// Replacement is raw text, as the DDS specification defines; string
/// parameters include their own quotes.
fn expandParameters(
    alloc: std.mem.Allocator,
    text: []const u8,
    params: []const []const u8,
) Error![]u8 {
    var expanded: std.ArrayList(u8) = .empty;
    errdefer expanded.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '%' and i + 1 < text.len and text[i + 1] >= '0' and text[i + 1] <= '9') {
            const index: usize = text[i + 1] - '0';
            if (index >= params.len) return error.InvalidExpression;
            try expanded.appendSlice(alloc, params[index]);
            i += 2;
        } else {
            try expanded.append(alloc, text[i]);
            i += 1;
        }
    }
    return expanded.toOwnedSlice(alloc);
}

/// Validate the expression grammar and parameter substitution without a
/// topic type. ContentFilteredTopic uses this because the topic type is not
/// known when the topic description is created.
pub fn validateSyntax(
    gpa: std.mem.Allocator,
    text: []const u8,
    params: []const []const u8,
) Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const expanded = try expandParameters(alloc, text, params);
    var parser = try Parser.init(expanded, alloc);
    const root = try parser.parseExpression();
    try parser.expectEof();
    _ = root;
}

/// Runtime field value used by `DynamicExpression`. Integers use i128 so
/// every IDL integer width fits without loss.
pub const FieldValue = union(enum) {
    int: i128,
    float: f64,
    boolean: bool,
    string: []const u8,
};

pub const FieldLookup = struct {
    context: *const anyopaque,
    get: *const fn (context: *const anyopaque, name: []const u8) ?FieldValue,
};

fn compareFieldValue(actual: FieldValue, op: CompareOp, literal: Literal) bool {
    switch (actual) {
        .int => |value| {
            const expected = switch (literal) {
                .int => |number| number,
                else => return false,
            };
            return compareOrdered(i128, value, op, expected);
        },
        .float => |value| {
            const expected = switch (literal) {
                .float => |number| number,
                .int => |number| @as(f64, @floatFromInt(number)),
                else => return false,
            };
            return compareOrdered(f64, value, op, expected);
        },
        .boolean => |value| {
            const expected = switch (literal) {
                .boolean => |flag| flag,
                else => return false,
            };
            return switch (op) {
                .eq => value == expected,
                .ne => value != expected,
                else => false,
            };
        },
        .string => |value| {
            const expected = switch (literal) {
                .string => |text| text,
                else => return false,
            };
            return compareStrings(value, op, expected);
        },
    }
}

fn evalDynamic(node: *const Node, lookup: FieldLookup) bool {
    return switch (node.*) {
        .bool_literal => |flag| flag,
        .not_node => |operand| !evalDynamic(operand, lookup),
        .and_node => |pair| evalDynamic(pair.lhs, lookup) and evalDynamic(pair.rhs, lookup),
        .or_node => |pair| evalDynamic(pair.lhs, lookup) or evalDynamic(pair.rhs, lookup),
        .compare => |comparison| {
            const actual = lookup.get(lookup.context, comparison.field) orelse return false;
            return compareFieldValue(actual, comparison.op, comparison.literal);
        },
        .like => |predicate| {
            const actual = lookup.get(lookup.context, predicate.field) orelse return false;
            const text = switch (actual) {
                .string => |value| value,
                else => return false,
            };
            return likeMatch(text, predicate.pattern) != predicate.negated;
        },
        .between => |predicate| {
            const actual = lookup.get(lookup.context, predicate.field) orelse return false;
            const inside = compareFieldValue(actual, .ge, predicate.low) and
                compareFieldValue(actual, .le, predicate.high);
            return inside != predicate.negated;
        },
    };
}

/// A compiled filter evaluated against runtime field lookups. Unknown fields
/// evaluate to false, matching the content-filtered-topic rule that a
/// non-matching sample is indistinguishable from one that never arrived.
pub const DynamicExpression = struct {
    arena: std.heap.ArenaAllocator,
    root: *const Node,
    source: []const u8 = "",
    parameter_values: []const []const u8 = &.{},

    pub fn init(gpa: std.mem.Allocator, text: []const u8) Error!DynamicExpression {
        return initWithParams(gpa, text, &.{});
    }

    pub fn initWithParams(
        gpa: std.mem.Allocator,
        text: []const u8,
        params: []const []const u8,
    ) Error!DynamicExpression {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const source = try alloc.dupe(u8, text);
        const parameter_copies = try alloc.alloc([]const u8, params.len);
        for (params, 0..) |parameter, index| {
            parameter_copies[index] = try alloc.dupe(u8, parameter);
        }
        const expanded = try expandParameters(alloc, text, params);
        var parser = try Parser.init(expanded, alloc);
        const root = try parser.parseExpression();
        try parser.expectEof();
        return .{
            .arena = arena,
            .root = root,
            .source = source,
            .parameter_values = parameter_copies,
        };
    }

    pub fn deinit(self: *DynamicExpression) void {
        self.arena.deinit();
    }

    pub fn sourceText(self: *const DynamicExpression) []const u8 {
        return self.source;
    }

    pub fn parameters(self: *const DynamicExpression) []const []const u8 {
        return self.parameter_values;
    }

    pub fn matches(self: *const DynamicExpression, lookup: FieldLookup) bool {
        return evalDynamic(self.root, lookup);
    }
};

/// A compiled filter for topic type `T`. Filters only support struct topic
/// types; other types can still instantiate the type (readers use it as an
/// optional field) but `init` returns `error.UnsupportedType`.
pub fn Expression(comptime T: type) type {
    return struct {
        const Self = @This();
        /// XTypes wrappers (`Alias`, `Appendable`, `Mutable`) are transparent
        /// for content filtering: expressions name the inner struct's fields.
        const Layout = key_mod.layoutType(T);

        arena: std.heap.ArenaAllocator,
        collection_profile: cdr.CollectionProfile = .standard,

        scratch: std.heap.ArenaAllocator,
        root: *const Node,
        /// Original expression text as supplied by the application.
        source: []const u8 = "",
        /// Original expression parameters (`%0`..`%9`).
        parameter_values: []const []const u8 = &.{},

        pub fn init(gpa: std.mem.Allocator, text: []const u8) Error!Self {
            if (comptime @typeInfo(Layout) != .@"struct") {
                return error.UnsupportedType;
            } else {
                var arena = std.heap.ArenaAllocator.init(gpa);
                errdefer arena.deinit();
                const alloc = arena.allocator();
                const source = try alloc.dupe(u8, text);
                var parser = try Parser.init(source, alloc);
                const root = try parser.parseExpression();
                try parser.expectEof();
                try validate(Layout, root);
                return .{
                    .arena = arena,
                    .scratch = std.heap.ArenaAllocator.init(gpa),
                    .root = root,
                    .source = source,
                };
            }
        }

        /// Create an expression after substituting `%0`..`%9` with the given
        /// DDS expression parameters. Replacement is raw text, as the DDS
        /// specification defines; string parameters include their own quotes.
        pub fn initWithParams(
            gpa: std.mem.Allocator,
            text: []const u8,
            params: []const []const u8,
        ) Error!Self {
            if (comptime @typeInfo(Layout) != .@"struct") {
                return error.UnsupportedType;
            } else {
                var arena = std.heap.ArenaAllocator.init(gpa);
                errdefer arena.deinit();
                const alloc = arena.allocator();
                const source = try alloc.dupe(u8, text);
                const parameter_copies = try alloc.alloc([]const u8, params.len);
                for (params, 0..) |parameter, index| {
                    parameter_copies[index] = try alloc.dupe(u8, parameter);
                }
                const expanded_copy = try expandParameters(alloc, text, params);
                var parser = try Parser.init(expanded_copy, alloc);
                const root = try parser.parseExpression();
                try parser.expectEof();
                try validate(Layout, root);
                return .{
                    .arena = arena,
                    .scratch = std.heap.ArenaAllocator.init(gpa),
                    .root = root,
                    .source = source,
                    .parameter_values = parameter_copies,
                };
            }
        }

        /// Original expression text, suitable for PID_CONTENT_FILTER_PROPERTY.
        pub fn sourceText(self: *const Self) []const u8 {
            return self.source;
        }

        /// Original expression parameters, suitable for
        /// PID_CONTENT_FILTER_PROPERTY.
        pub fn parameters(self: *const Self) []const []const u8 {
            return self.parameter_values;
        }

        pub fn deinit(self: *Self) void {
            self.arena.deinit();
            self.scratch.deinit();
        }

        pub fn matches(self: *const Self, value: T) bool {
            return switch (comptime @typeInfo(Layout)) {
                .@"struct" => eval(Layout, self.root, key_mod.unwrapValue(T, value)),
                else => blk: {
                    std.mem.doNotOptimizeAway(value);
                    break :blk false;
                },
            };
        }

        /// Decode a CDR-encapsulated sample and evaluate the filter. Decoding
        /// failures are treated as non-matches.
        pub fn matchesPayload(self: *Self, payload: []const u8) bool {
            const header = cdr.parseEncapsulation(payload) catch return false;
            var decoder = cdr.Decoder.initWithVersion(
                payload[cdr.ENCAPSULATION_SIZE..],
                header.representation.endian(),
                header.representation.version(),
            );
            decoder.collection_profile = self.collection_profile;
            _ = self.scratch.reset(.retain_capacity);
            const value = cdr.decodeAlloc(&decoder, T, self.scratch.allocator()) catch return false;
            return self.matches(value);
        }
    };
}

const TestSample = struct {
    value: u32,
    ratio: f64,
    active: bool,
    label: []const u8,
};

fn testSample(value: u32, ratio: f64, active: bool, label: []const u8) TestSample {
    return .{ .value = value, .ratio = ratio, .active = active, .label = label };
}

test "filter comparisons and boolean operators" {
    const allocator = std.testing.allocator;
    var filter = try Expression(TestSample).init(allocator, "value >= 10 AND (active = TRUE OR ratio < 0.5)");
    defer filter.deinit();

    try std.testing.expect(filter.matches(testSample(5, 0.9, false, "x")) == false);
    try std.testing.expect(filter.matches(testSample(15, 0.9, true, "x")));
    try std.testing.expect(filter.matches(testSample(15, 0.2, false, "x")));
    try std.testing.expect(filter.matches(testSample(10, 0.2, false, "x")));
    try std.testing.expect(filter.matches(testSample(9, 0.2, false, "x")) == false);
}

test "filter string, float and NOT comparisons" {
    const allocator = std.testing.allocator;
    var filter = try Expression(TestSample).init(allocator, "NOT label <> 'alpha' AND ratio >= 1.5");
    defer filter.deinit();

    try std.testing.expect(filter.matches(testSample(0, 2.0, false, "alpha")));
    try std.testing.expect(filter.matches(testSample(0, 2.0, false, "beta")) == false);
    try std.testing.expect(filter.matches(testSample(0, 1.0, false, "alpha")) == false);
}

test "filter expression parameters are substituted" {
    const allocator = std.testing.allocator;
    var filter = try Expression(TestSample).initWithParams(
        allocator,
        "value >= %0 AND label = %1",
        &.{ "10", "'alpha'" },
    );
    defer filter.deinit();
    try std.testing.expect(filter.matches(testSample(15, 0, false, "alpha")));
    try std.testing.expect(!filter.matches(testSample(5, 0, false, "alpha")));
    try std.testing.expect(!filter.matches(testSample(15, 0, false, "beta")));
    // A placeholder without a matching parameter is rejected.
    try std.testing.expectError(
        error.InvalidExpression,
        Expression(TestSample).initWithParams(allocator, "value >= %1", &.{"10"}),
    );
}

test "filter rejects invalid expressions and unknown fields" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidExpression, Expression(TestSample).init(allocator, "value >="));
    try std.testing.expectError(error.InvalidExpression, Expression(TestSample).init(allocator, "value 10"));
    try std.testing.expectError(error.UnknownField, Expression(TestSample).init(allocator, "missing = 1"));
    try std.testing.expectError(error.InvalidExpression, Expression(TestSample).init(allocator, "value = 'unterminated"));
}

test "dynamic expression evaluates runtime field lookups" {
    const allocator = std.testing.allocator;
    var dynamic_filter = try DynamicExpression.initWithParams(
        allocator,
        "value >= %0 AND label = 'ok'",
        &.{"10"},
    );
    defer dynamic_filter.deinit();

    const Ctx = struct {
        value: i128,
        label: []const u8,

        fn get(context: *const anyopaque, name: []const u8) ?FieldValue {
            const self: *const @This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, name, "value")) return .{ .int = self.value };
            if (std.mem.eql(u8, name, "label")) return .{ .string = self.label };
            return null;
        }
    };
    const yes = Ctx{ .value = 12, .label = "ok" };
    try std.testing.expect(dynamic_filter.matches(.{ .context = &yes, .get = Ctx.get }));
    const low = Ctx{ .value = 9, .label = "ok" };
    try std.testing.expect(!dynamic_filter.matches(.{ .context = &low, .get = Ctx.get }));
    const wrong_label = Ctx{ .value = 12, .label = "no" };
    try std.testing.expect(!dynamic_filter.matches(.{ .context = &wrong_label, .get = Ctx.get }));
}

test "filter LIKE predicates" {
    const allocator = std.testing.allocator;
    var prefix = try Expression(TestSample).init(allocator, "label LIKE 'al%'");
    defer prefix.deinit();
    try std.testing.expect(prefix.matches(testSample(0, 0, false, "alpha")));
    try std.testing.expect(!prefix.matches(testSample(0, 0, false, "beta")));

    var single = try Expression(TestSample).init(allocator, "label LIKE '_lpha'");
    defer single.deinit();
    try std.testing.expect(single.matches(testSample(0, 0, false, "alpha")));
    try std.testing.expect(!single.matches(testSample(0, 0, false, "aalpa")));

    var negated = try Expression(TestSample).init(allocator, "label NOT LIKE '%a'");
    defer negated.deinit();
    try std.testing.expect(negated.matches(testSample(0, 0, false, "bet")));
    try std.testing.expect(!negated.matches(testSample(0, 0, false, "alpha")));
    try std.testing.expect(!negated.matches(testSample(0, 0, false, "beta")));

    // LIKE against a non-string field evaluates to false.
    var wrong_type = try Expression(TestSample).init(allocator, "value LIKE '1%'");
    defer wrong_type.deinit();
    try std.testing.expect(!wrong_type.matches(testSample(15, 0, false, "alpha")));
}

test "filter BETWEEN predicates" {
    const allocator = std.testing.allocator;
    var inside = try Expression(TestSample).init(allocator, "value BETWEEN 10 AND 20");
    defer inside.deinit();
    try std.testing.expect(inside.matches(testSample(10, 0, false, "x")));
    try std.testing.expect(inside.matches(testSample(20, 0, false, "x")));
    try std.testing.expect(!inside.matches(testSample(9, 0, false, "x")));
    try std.testing.expect(!inside.matches(testSample(21, 0, false, "x")));

    var negated = try Expression(TestSample).init(allocator, "value NOT BETWEEN 10 AND 20");
    defer negated.deinit();
    try std.testing.expect(negated.matches(testSample(5, 0, false, "x")));
    try std.testing.expect(!negated.matches(testSample(15, 0, false, "x")));

    var floats = try Expression(TestSample).init(allocator, "ratio BETWEEN 0.5 AND 1.5");
    defer floats.deinit();
    try std.testing.expect(floats.matches(testSample(0, 0.5, false, "x")));
    try std.testing.expect(!floats.matches(testSample(0, 1.6, false, "x")));

    var strings = try Expression(TestSample).init(allocator, "label BETWEEN 'a' AND 'm'");
    defer strings.deinit();
    try std.testing.expect(strings.matches(testSample(0, 0, false, "alpha")));
    try std.testing.expect(!strings.matches(testSample(0, 0, false, "zeta")));
}

test "dynamic expression supports LIKE and BETWEEN" {
    const allocator = std.testing.allocator;
    var filter = try DynamicExpression.init(allocator, "label LIKE 'a%' AND value BETWEEN 10 AND 20");
    defer filter.deinit();

    const Ctx = struct {
        value: i128,
        label: []const u8,

        fn get(context: *const anyopaque, name: []const u8) ?FieldValue {
            const self: *const @This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, name, "value")) return .{ .int = self.value };
            if (std.mem.eql(u8, name, "label")) return .{ .string = self.label };
            return null;
        }
    };
    try std.testing.expect(filter.matches(.{ .context = &Ctx{ .value = 15, .label = "alpha" }, .get = Ctx.get }));
    try std.testing.expect(!filter.matches(.{ .context = &Ctx{ .value = 15, .label = "beta" }, .get = Ctx.get }));
    try std.testing.expect(!filter.matches(.{ .context = &Ctx{ .value = 25, .label = "alpha" }, .get = Ctx.get }));
}

test "fuzz: random filter expressions do not panic" {
    const alphabet = "abc.<>=!()'\"%0123456789 ANDORNOTLIKEBETWEENTRUEFALSE\t\n";
    var prng = std.Random.DefaultPrng.init(0x6669_6c74);
    const random = prng.random();
    var text: [256]u8 = undefined;
    var iteration: usize = 0;
    while (iteration < 256) : (iteration += 1) {
        const len = random.intRangeAtMost(usize, 0, text.len);
        for (text[0..len]) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        var expression = DynamicExpression.init(std.testing.allocator, text[0..len]) catch continue;
        expression.deinit();
    }
}

test "content filters read fields through XTypes wrapper layers" {
    const Inner = struct { value: u32, label: []const u8 };
    const Wrapped = struct {
        pub const xtypes_extensible_inner = Inner;
        value: Inner,
    };
    var expression = try Expression(Wrapped).init(std.testing.allocator, "value > 10 AND label LIKE 'ab%'");
    defer expression.deinit();
    try std.testing.expect(expression.matches(.{ .value = .{ .value = 11, .label = "abc" } }));
    try std.testing.expect(!expression.matches(.{ .value = .{ .value = 9, .label = "abc" } }));
    try std.testing.expect(!expression.matches(.{ .value = .{ .value = 11, .label = "xyz" } }));
}
