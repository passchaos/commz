//! Recursive-descent parser for the IDL subset used by DDS topic types.
//!
//! The parser produces an arena-owned AST. Unsupported constructs are
//! rejected with a positioned diagnostic instead of being silently dropped.

const std = @import("std");
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");

pub const Diagnostic = ast.Diagnostic;

pub const Error = error{ InvalidIdl, OutOfMemory };

const reserved_words = [_][]const u8{
    "abstract",    "any",        "attribute", "bitfield",   "bitmask",
    "bitset",      "boolean",    "case",      "char",       "component",
    "const",       "consumes",   "context",   "custom",     "default",
    "double",      "emits",      "enum",      "exception",  "factory",
    "false",       "find",       "float",     "getraises",  "in",
    "inout",       "int8",       "int16",     "int32",      "int64",
    "interface",   "local",      "long",      "map",        "module",
    "multiple",    "native",     "object",    "octet",      "oneway",
    "out",         "primarykey", "private",   "provides",   "public",
    "publishes",   "raises",     "readonly",  "sequence",   "setraises",
    "short",       "string",     "struct",    "supports",   "switch",
    "truncatable", "true",       "typeid",    "typeprefix", "typedef",
    "uint8",       "uint16",     "uint32",    "uint64",     "union",
    "unsigned",    "uses",       "valuetype", "ValueBase",  "void",
    "wchar",       "wstring",
};

fn isReserved(word: []const u8) bool {
    for (reserved_words) |reserved| {
        if (std.mem.eql(u8, word, reserved)) return true;
    }
    return false;
}

pub const Parser = struct {
    gpa: std.mem.Allocator,
    tokens: []const lexer.Token,
    pos: usize = 0,
    diagnostics: *std.ArrayList(Diagnostic),

    pub fn init(
        gpa: std.mem.Allocator,
        tokens: []const lexer.Token,
        diagnostics: *std.ArrayList(Diagnostic),
    ) Parser {
        return .{ .gpa = gpa, .tokens = tokens, .diagnostics = diagnostics };
    }

    pub fn parseFile(self: *Parser) Error!ast.File {
        var definitions: std.ArrayList(ast.Definition) = .empty;
        while (self.peek().kind != .eof) {
            const parsed = try self.definition() orelse continue;
            try definitions.append(self.gpa, parsed);
        }
        return .{ .definitions = try definitions.toOwnedSlice(self.gpa) };
    }

    fn peek(self: *const Parser) lexer.Token {
        return self.tokens[@min(self.pos, self.tokens.len - 1)];
    }

    fn peekAt(self: *const Parser, offset: usize) lexer.Token {
        return self.tokens[@min(self.pos + offset, self.tokens.len - 1)];
    }

    fn advance(self: *Parser) lexer.Token {
        const token = self.peek();
        if (token.kind != .eof) self.pos += 1;
        return token;
    }

    fn at(self: *const Parser, kind: lexer.Kind) bool {
        return self.peek().kind == kind;
    }

    fn eat(self: *Parser, kind: lexer.Kind) bool {
        if (!self.at(kind)) return false;
        _ = self.advance();
        return true;
    }

    fn expect(self: *Parser, kind: lexer.Kind) Error!lexer.Token {
        if (!self.at(kind)) return self.fail(self.peek(), "expected {s}, found {s}", .{
            @tagName(kind),
            tokenName(self.peek()),
        });
        return self.advance();
    }

    fn atKeyword(self: *const Parser, word: []const u8) bool {
        const token = self.peek();
        return token.kind == .identifier and std.mem.eql(u8, token.text, word);
    }

    fn eatKeyword(self: *Parser, word: []const u8) bool {
        if (!self.atKeyword(word)) return false;
        _ = self.advance();
        return true;
    }

    fn expectKeyword(self: *Parser, word: []const u8) Error!lexer.Token {
        if (!self.atKeyword(word)) return self.fail(self.peek(), "expected '{s}', found {s}", .{
            word,
            tokenName(self.peek()),
        });
        return self.advance();
    }

    fn expectName(self: *Parser) Error![]const u8 {
        const token = self.peek();
        if (token.kind != .identifier) return self.fail(token, "expected an identifier, found {s}", .{tokenName(token)});
        if (isReserved(token.text)) return self.fail(token, "'{s}' is a reserved word", .{token.text});
        _ = self.advance();
        return token.text;
    }

    fn fail(self: *Parser, token: lexer.Token, comptime fmt: []const u8, args: anytype) Error {
        const message = std.fmt.allocPrint(self.gpa, fmt, args) catch return error.OutOfMemory;
        self.diagnostics.append(self.gpa, .{
            .line = token.line,
            .column = token.column,
            .message = message,
        }) catch return error.OutOfMemory;
        return error.InvalidIdl;
    }

    fn definition(self: *Parser) Error!?ast.Definition {
        if (self.peek().kind == .include) {
            const token = self.advance();
            return .{ .include = .{ .loc = loc(token), .path = token.text, .system = token.system } };
        }
        const annotations = try self.parseAnnotations();
        if (self.eat(.semicolon)) return null;
        if (self.atKeyword("module")) return .{ .module = try self.moduleDef(annotations) };
        if (self.atKeyword("struct")) {
            const value = try self.structDef(annotations) orelse return null;
            return .{ .struct_ = value };
        }
        if (self.atKeyword("enum")) return .{ .enum_ = try self.enumDef(annotations) };
        if (self.atKeyword("union")) {
            const value = try self.unionDef(annotations) orelse return null;
            return .{ .union_ = value };
        }
        if (self.atKeyword("bitmask")) return .{ .bitmask = try self.bitmaskDef(annotations) };
        if (self.atKeyword("bitset")) return .{ .bitset = try self.bitsetDef(annotations) };
        if (self.atKeyword("typedef")) return .{ .typedef = try self.typedefDef(annotations) };
        if (self.atKeyword("const")) return .{ .const_ = try self.constDef(annotations) };
        return self.fail(self.peek(), "unsupported IDL declaration '{s}'", .{tokenName(self.peek())});
    }

    fn parseAnnotations(self: *Parser) Error![]const ast.Annotation {
        var list: std.ArrayList(ast.Annotation) = .empty;
        while (self.eat(.at)) {
            const name = try self.scopedName();
            var args: std.ArrayList(ast.Arg) = .empty;
            if (self.eat(.l_paren)) {
                if (!self.at(.r_paren)) {
                    while (true) {
                        try args.append(self.gpa, try self.annotationArg());
                        if (!self.eat(.comma)) break;
                    }
                }
                _ = try self.expect(.r_paren);
            }
            try list.append(self.gpa, .{
                .name = name,
                .args = try args.toOwnedSlice(self.gpa),
            });
        }
        return list.toOwnedSlice(self.gpa);
    }

    fn annotationArg(self: *Parser) Error!ast.Arg {
        if (self.peek().kind == .identifier and self.peekAt(1).kind == .equal) {
            const name = self.advance().text;
            _ = self.advance();
            return .{ .name = name, .value = try self.expr() };
        }
        return .{ .value = try self.expr() };
    }

    fn moduleDef(self: *Parser, annotations: []const ast.Annotation) Error!ast.ModuleDef {
        const start = self.peek();
        _ = try self.expectKeyword("module");
        const name = try self.expectName();
        _ = try self.expect(.l_brace);
        var definitions: std.ArrayList(ast.Definition) = .empty;
        while (!self.at(.r_brace)) {
            if (self.at(.eof)) return self.fail(self.peek(), "unterminated module '{s}'", .{name});
            const parsed = try self.definition() orelse continue;
            try definitions.append(self.gpa, parsed);
        }
        _ = try self.expect(.r_brace);
        _ = try self.expect(.semicolon);
        return .{
            .loc = loc(start),
            .name = name,
            .annotations = annotations,
            .definitions = try definitions.toOwnedSlice(self.gpa),
        };
    }

    fn structDef(self: *Parser, annotations: []const ast.Annotation) Error!?ast.StructDef {
        const start = self.peek();
        _ = try self.expectKeyword("struct");
        const name = try self.expectName();
        if (self.at(.colon)) return self.fail(self.peek(), "struct inheritance is not supported", .{});
        if (self.eat(.semicolon)) return null; // forward declaration
        _ = try self.expect(.l_brace);
        var members: std.ArrayList(ast.Member) = .empty;
        while (!self.at(.r_brace)) {
            if (self.at(.eof)) return self.fail(self.peek(), "unterminated struct '{s}'", .{name});
            try members.append(self.gpa, try self.member());
        }
        _ = try self.expect(.r_brace);
        _ = try self.expect(.semicolon);
        return .{ .loc = loc(start), .name = name, .annotations = annotations, .members = try members.toOwnedSlice(self.gpa) };
    }

    fn member(self: *Parser) Error!ast.Member {
        const start = self.peek();
        const annotations = try self.parseAnnotations();
        const type_spec = try self.typeSpec();
        const declarators = try self.parseDeclarators();
        _ = try self.expect(.semicolon);
        return .{ .loc = loc(start), .annotations = annotations, .type_spec = type_spec, .declarators = declarators };
    }

    fn parseDeclarators(self: *Parser) Error![]const ast.Declarator {
        var list: std.ArrayList(ast.Declarator) = .empty;
        while (true) {
            try list.append(self.gpa, try self.parseDeclarator());
            if (!self.eat(.comma)) break;
        }
        return list.toOwnedSlice(self.gpa);
    }

    fn parseDeclarator(self: *Parser) Error!ast.Declarator {
        const start = self.peek();
        // rosidl-generated IDL uses IDL keywords (`map`, `sequence`,
        // `component`) as member names; they are unambiguous in declarator
        // position.
        const name = try self.expectDeclaratorName();
        var dims: std.ArrayList(*ast.Expr) = .empty;
        while (self.eat(.l_bracket)) {
            try dims.append(self.gpa, try self.expr());
            _ = try self.expect(.r_bracket);
        }
        return .{ .loc = loc(start), .name = name, .dims = try dims.toOwnedSlice(self.gpa) };
    }

    fn expectDeclaratorName(self: *Parser) Error![]const u8 {
        const token = self.peek();
        if (token.kind != .identifier) {
            return self.fail(token, "expected an identifier, found {s}", .{tokenName(token)});
        }
        _ = self.advance();
        return token.text;
    }

    fn enumDef(self: *Parser, annotations: []const ast.Annotation) Error!ast.EnumDef {
        const start = self.peek();
        _ = try self.expectKeyword("enum");
        const name = try self.expectName();
        _ = try self.expect(.l_brace);
        var literals: std.ArrayList(ast.EnumLiteral) = .empty;
        while (true) {
            const literal_start = self.peek();
            const literal_annotations = try self.parseAnnotations();
            const literal_name = try self.expectName();
            try literals.append(self.gpa, .{
                .loc = loc(literal_start),
                .name = literal_name,
                .annotations = literal_annotations,
            });
            if (!self.eat(.comma)) break;
            if (self.at(.r_brace)) break;
        }
        _ = try self.expect(.r_brace);
        _ = try self.expect(.semicolon);
        return .{ .loc = loc(start), .name = name, .annotations = annotations, .literals = try literals.toOwnedSlice(self.gpa) };
    }

    fn unionDef(self: *Parser, annotations: []const ast.Annotation) Error!?ast.UnionDef {
        const start = self.peek();
        _ = try self.expectKeyword("union");
        const name = try self.expectName();
        if (self.eat(.semicolon)) return null; // forward declaration
        _ = try self.expectKeyword("switch");
        _ = try self.expect(.l_paren);
        const discriminator = try self.typeSpec();
        _ = try self.expect(.r_paren);
        _ = try self.expect(.l_brace);
        var cases: std.ArrayList(ast.UnionCase) = .empty;
        while (!self.at(.r_brace)) {
            if (self.at(.eof)) return self.fail(self.peek(), "unterminated union '{s}'", .{name});
            try cases.append(self.gpa, try self.unionCase());
        }
        _ = try self.expect(.r_brace);
        _ = try self.expect(.semicolon);
        return .{
            .loc = loc(start),
            .name = name,
            .annotations = annotations,
            .discriminator = discriminator,
            .cases = try cases.toOwnedSlice(self.gpa),
        };
    }

    fn unionCase(self: *Parser) Error!ast.UnionCase {
        const start = self.peek();
        const before = try self.parseAnnotations();
        var labels: std.ArrayList(*ast.Expr) = .empty;
        var is_default = false;
        if (self.eatKeyword("default")) {
            is_default = true;
            _ = try self.expect(.colon);
        } else {
            _ = try self.expectKeyword("case");
            while (true) {
                try labels.append(self.gpa, try self.expr());
                if (!self.eat(.comma)) break;
            }
            _ = try self.expect(.colon);
        }
        const after = try self.parseAnnotations();
        const annotations = try self.gpa.alloc(ast.Annotation, before.len + after.len);
        @memcpy(annotations[0..before.len], before);
        @memcpy(annotations[before.len..], after);
        const type_spec = try self.typeSpec();
        const declarator = try self.parseDeclarator();
        _ = try self.expect(.semicolon);
        return .{
            .loc = loc(start),
            .annotations = annotations,
            .labels = try labels.toOwnedSlice(self.gpa),
            .is_default = is_default,
            .type_spec = type_spec,
            .declarator = declarator,
        };
    }

    fn bitmaskDef(self: *Parser, annotations: []const ast.Annotation) Error!ast.BitmaskDef {
        const start = self.peek();
        _ = try self.expectKeyword("bitmask");
        const name = try self.expectName();
        _ = try self.expect(.l_brace);
        var flags: std.ArrayList([]const u8) = .empty;
        while (!self.at(.r_brace)) {
            _ = try self.parseAnnotations();
            try flags.append(self.gpa, try self.expectName());
            if (!self.eat(.comma)) break;
        }
        _ = try self.expect(.r_brace);
        _ = try self.expect(.semicolon);
        return .{ .loc = loc(start), .name = name, .annotations = annotations, .flags = try flags.toOwnedSlice(self.gpa) };
    }

    fn bitsetDef(self: *Parser, annotations: []const ast.Annotation) Error!ast.BitsetDef {
        const start = self.peek();
        _ = try self.expectKeyword("bitset");
        const name = try self.expectName();
        _ = try self.expect(.l_brace);
        var fields: std.ArrayList(ast.Bitfield) = .empty;
        while (!self.at(.r_brace)) {
            if (self.at(.eof)) return self.fail(self.peek(), "unterminated bitset '{s}'", .{name});
            const field_start = self.peek();
            _ = try self.expectKeyword("bitfield");
            _ = try self.expect(.l_angle);
            const bits = try self.expr();
            var holder: ?*ast.TypeSpec = null;
            if (self.eat(.comma)) holder = try self.typeSpec();
            _ = try self.expect(.r_angle);
            var names: std.ArrayList([]const u8) = .empty;
            if (!self.at(.semicolon)) {
                while (true) {
                    try names.append(self.gpa, try self.expectName());
                    if (!self.eat(.comma)) break;
                }
            }
            _ = try self.expect(.semicolon);
            try fields.append(self.gpa, .{
                .loc = loc(field_start),
                .bits = bits,
                .holder = holder,
                .names = try names.toOwnedSlice(self.gpa),
            });
        }
        _ = try self.expect(.r_brace);
        _ = try self.expect(.semicolon);
        return .{ .loc = loc(start), .name = name, .annotations = annotations, .fields = try fields.toOwnedSlice(self.gpa) };
    }

    fn typedefDef(self: *Parser, annotations: []const ast.Annotation) Error!ast.TypedefDef {
        const start = self.peek();
        _ = try self.expectKeyword("typedef");
        const type_spec = try self.typeSpec();
        const declarator = try self.parseDeclarator();
        _ = try self.expect(.semicolon);
        return .{
            .loc = loc(start),
            .name = declarator.name,
            .annotations = annotations,
            .type_spec = type_spec,
            .dims = declarator.dims,
        };
    }

    fn constDef(self: *Parser, annotations: []const ast.Annotation) Error!ast.ConstDef {
        const start = self.peek();
        _ = try self.expectKeyword("const");
        const type_spec = try self.typeSpec();
        const name = try self.expectName();
        _ = try self.expect(.equal);
        const value = try self.expr();
        _ = try self.expect(.semicolon);
        return .{
            .loc = loc(start),
            .name = name,
            .annotations = annotations,
            .type_spec = type_spec,
            .value = value,
        };
    }

    fn typeSpec(self: *Parser) Error!*ast.TypeSpec {
        const node = try self.gpa.create(ast.TypeSpec);
        if (self.eatKeyword("unsigned")) {
            if (self.eatKeyword("short")) {
                node.* = .{ .primitive = .uint16 };
            } else if (self.eatKeyword("long")) {
                if (self.eatKeyword("long")) {
                    node.* = .{ .primitive = .uint64 };
                } else {
                    node.* = .{ .primitive = .uint32 };
                }
            } else {
                return self.fail(self.peek(), "expected 'short' or 'long' after 'unsigned'", .{});
            }
            return node;
        }
        if (self.eatKeyword("short")) {
            node.* = .{ .primitive = .int16 };
            return node;
        }
        if (self.eatKeyword("long")) {
            if (self.eatKeyword("double")) {
                node.* = .{ .primitive = .float128 };
            } else if (self.eatKeyword("long")) {
                node.* = .{ .primitive = .int64 };
            } else {
                node.* = .{ .primitive = .int32 };
            }
            return node;
        }
        if (self.eatKeyword("float")) {
            node.* = .{ .primitive = .float32 };
            return node;
        }
        if (self.eatKeyword("double")) {
            node.* = .{ .primitive = .float64 };
            return node;
        }
        if (self.eatKeyword("boolean")) {
            node.* = .{ .primitive = .boolean };
            return node;
        }
        if (self.eatKeyword("char")) {
            node.* = .{ .primitive = .char };
            return node;
        }
        if (self.eatKeyword("wchar")) {
            node.* = .{ .primitive = .wchar };
            return node;
        }
        if (self.eatKeyword("octet")) {
            node.* = .{ .primitive = .octet };
            return node;
        }
        inline for (.{
            .{ "int8", ast.Primitive.int8 },
            .{ "uint8", ast.Primitive.uint8 },
            .{ "int16", ast.Primitive.int16 },
            .{ "uint16", ast.Primitive.uint16 },
            .{ "int32", ast.Primitive.int32 },
            .{ "uint32", ast.Primitive.uint32 },
            .{ "int64", ast.Primitive.int64 },
            .{ "uint64", ast.Primitive.uint64 },
        }) |entry| {
            if (self.eatKeyword(entry[0])) {
                node.* = .{ .primitive = entry[1] };
                return node;
            }
        }
        if (self.eatKeyword("string") or self.eatKeyword("wstring")) {
            const wide = std.mem.eql(u8, self.tokens[self.pos - 1].text, "wstring");
            var bound: ?*ast.Expr = null;
            if (self.eat(.l_angle)) {
                bound = try self.expr();
                _ = try self.expect(.r_angle);
            }
            node.* = .{ .string = .{ .wide = wide, .bound = bound } };
            return node;
        }
        if (self.eatKeyword("sequence")) {
            _ = try self.expect(.l_angle);
            const element = try self.typeSpec();
            var bound: ?*ast.Expr = null;
            if (self.eat(.comma)) bound = try self.expr();
            _ = try self.expect(.r_angle);
            node.* = .{ .sequence = .{ .element = element, .bound = bound } };
            return node;
        }
        if (self.eatKeyword("map")) {
            _ = try self.expect(.l_angle);
            const key = try self.typeSpec();
            _ = try self.expect(.comma);
            const value = try self.typeSpec();
            var bound: ?*ast.Expr = null;
            if (self.eat(.comma)) bound = try self.expr();
            _ = try self.expect(.r_angle);
            node.* = .{ .map = .{ .key = key, .value = value, .bound = bound } };
            return node;
        }
        node.* = .{ .named = try self.scopedName() };
        return node;
    }

    fn scopedName(self: *Parser) Error![]const u8 {
        var buffer: std.ArrayList(u8) = .empty;
        if (self.eat(.scope)) try buffer.appendSlice(self.gpa, "::");
        const first = self.peek();
        if (first.kind != .identifier) return self.fail(first, "expected an identifier, found {s}", .{tokenName(first)});
        _ = self.advance();
        try buffer.appendSlice(self.gpa, first.text);
        while (self.eat(.scope)) {
            try buffer.appendSlice(self.gpa, "::");
            const part = self.peek();
            if (part.kind != .identifier) return self.fail(part, "expected an identifier after '::'", .{});
            _ = self.advance();
            try buffer.appendSlice(self.gpa, part.text);
        }
        return buffer.toOwnedSlice(self.gpa);
    }

    fn expr(self: *Parser) Error!*ast.Expr {
        return self.binaryExpr(0);
    }

    fn binaryExpr(self: *Parser, min_precedence: u8) Error!*ast.Expr {
        var lhs = try self.unaryExpr();
        while (true) {
            const op = binaryOp(self.peek().kind) orelse break;
            const precedence = binaryPrecedence(op);
            if (precedence < min_precedence) break;
            _ = self.advance();
            const rhs = try self.binaryExpr(precedence + 1);
            const node = try self.gpa.create(ast.Expr);
            node.* = .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } };
            lhs = node;
        }
        return lhs;
    }

    fn unaryExpr(self: *Parser) Error!*ast.Expr {
        if (self.eat(.minus)) {
            const node = try self.gpa.create(ast.Expr);
            node.* = .{ .unary = .{ .op = .negate, .operand = try self.unaryExpr() } };
            return node;
        }
        if (self.eat(.plus)) {
            const node = try self.gpa.create(ast.Expr);
            node.* = .{ .unary = .{ .op = .plus, .operand = try self.unaryExpr() } };
            return node;
        }
        if (self.eat(.tilde)) {
            const node = try self.gpa.create(ast.Expr);
            node.* = .{ .unary = .{ .op = .bit_not, .operand = try self.unaryExpr() } };
            return node;
        }
        return self.primary();
    }

    fn primary(self: *Parser) Error!*ast.Expr {
        const token = self.peek();
        const node = try self.gpa.create(ast.Expr);
        switch (token.kind) {
            .integer => {
                _ = self.advance();
                node.* = .{ .int = token.int_value };
            },
            .float => {
                _ = self.advance();
                node.* = .{ .float = token.float_value };
            },
            .string => {
                _ = self.advance();
                const first = lexer.unescape(self.gpa, token.text) catch return error.InvalidIdl;
                // IDL concatenates adjacent string literals, which is how
                // tools emit multi-line `@verbatim` text.
                if (!self.at(.string)) {
                    node.* = .{ .string = first };
                } else {
                    var joined: std.ArrayList(u8) = .empty;
                    try joined.appendSlice(self.gpa, first);
                    while (self.at(.string)) {
                        const part_token = self.advance();
                        const part = lexer.unescape(self.gpa, part_token.text) catch return error.InvalidIdl;
                        try joined.appendSlice(self.gpa, part);
                    }
                    node.* = .{ .string = try joined.toOwnedSlice(self.gpa) };
                }
            },
            .character => {
                _ = self.advance();
                const decoded = lexer.unescape(self.gpa, token.text) catch return error.InvalidIdl;
                if (decoded.len != 1) return self.fail(token, "character literal must encode one octet", .{});
                node.* = .{ .character = decoded[0] };
            },
            .identifier => {
                if (std.mem.eql(u8, token.text, "true")) {
                    _ = self.advance();
                    node.* = .{ .boolean = true };
                } else if (std.mem.eql(u8, token.text, "false")) {
                    _ = self.advance();
                    node.* = .{ .boolean = false };
                } else {
                    node.* = .{ .name = try self.scopedName() };
                }
            },
            .scope => node.* = .{ .name = try self.scopedName() },
            .l_paren => {
                _ = self.advance();
                const inner = try self.expr();
                _ = try self.expect(.r_paren);
                return inner;
            },
            else => return self.fail(token, "expected an expression, found {s}", .{tokenName(token)}),
        }
        return node;
    }
};

fn loc(token: lexer.Token) ast.Loc {
    return .{ .line = token.line, .column = token.column };
}

fn binaryOp(kind: lexer.Kind) ?ast.BinaryOp {
    return switch (kind) {
        .star => .mul,
        .slash => .div,
        .percent => .mod,
        .plus => .add,
        .minus => .sub,
        .shift_left => .shift_left,
        .shift_right => .shift_right,
        .amp => .bit_and,
        .caret => .bit_xor,
        .pipe => .bit_or,
        else => null,
    };
}

fn binaryPrecedence(op: ast.BinaryOp) u8 {
    return switch (op) {
        .mul, .div, .mod => 6,
        .add, .sub => 5,
        .shift_left, .shift_right => 4,
        .bit_and => 3,
        .bit_xor => 2,
        .bit_or => 1,
    };
}

fn tokenName(token: lexer.Token) []const u8 {
    return switch (token.kind) {
        .identifier => token.text,
        .integer, .float, .string, .character => "literal",
        .eof => "end of file",
        else => @tagName(token.kind),
    };
}

/// Parse a complete source buffer. Diagnostics are appended to `diagnostics`.
pub fn parse(
    gpa: std.mem.Allocator,
    source: []const u8,
    diagnostics: *std.ArrayList(Diagnostic),
) !ast.File {
    const tokens = lexer.tokenize(gpa, source) catch |err| {
        const message = std.fmt.allocPrint(gpa, "lexical error: {s}", .{@errorName(err)}) catch return error.OutOfMemory;
        diagnostics.append(gpa, .{ .line = 0, .column = 0, .message = message }) catch return error.OutOfMemory;
        return error.InvalidIdl;
    };
    var parser = Parser.init(gpa, tokens, diagnostics);
    return parser.parseFile();
}

test "parser handles modules, annotations and members" {
    const source =
        \\module demo {
        \\  const long MAX_POINTS = 8;
        \\  @appendable
        \\  struct Point {
        \\    @key long x;
        \\    @key long y;
        \\    string<16> label;
        \\    sequence<long, MAX_POINTS> values;
        \\    map<string, long, 4> attrs;
        \\    long grid[2][3];
        \\  };
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const file = try parse(arena.allocator(), source, &diagnostics);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), file.definitions.len);
    const module = file.definitions[0].module;
    try std.testing.expectEqualStrings("demo", module.name);
    try std.testing.expectEqual(@as(usize, 2), module.definitions.len);
    try std.testing.expectEqualStrings("MAX_POINTS", module.definitions[0].const_.name);

    const point = module.definitions[1].struct_;
    try std.testing.expectEqualStrings("Point", point.name);
    try std.testing.expectEqual(@as(usize, 1), point.annotations.len);
    try std.testing.expectEqualStrings("appendable", point.annotations[0].name);
    try std.testing.expectEqual(@as(usize, 6), point.members.len);
    try std.testing.expectEqualStrings("key", point.members[0].annotations[0].name);
    try std.testing.expectEqual(@as(usize, 2), point.members[5].declarators[0].dims.len);
    try std.testing.expect(std.meta.activeTag(point.members[2].type_spec.*) == .string);
    try std.testing.expect(std.meta.activeTag(point.members[3].type_spec.*) == .sequence);
    try std.testing.expect(std.meta.activeTag(point.members[4].type_spec.*) == .map);
}

test "parser handles enums, unions, bitmasks and bitsets" {
    const source =
        \\module demo {
        \\  enum Color { RED, GREEN, BLUE };
        \\  union Value switch (Color) {
        \\    case RED: long red;
        \\    case GREEN: string green;
        \\  };
        \\  @bit_bound(16)
        \\  bitmask Flags { read, write, exec };
        \\  bitset Bits {
        \\    bitfield<3> a;
        \\    bitfield<1> b;
        \\    bitfield<4>;
        \\    bitfield<12, short> d, e;
        \\  };
        \\  typedef sequence<Value, 4> ValueSeq;
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const file = try parse(arena.allocator(), source, &diagnostics);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
    const module = file.definitions[0].module;
    try std.testing.expectEqual(@as(usize, 5), module.definitions.len);
    try std.testing.expectEqual(@as(usize, 3), module.definitions[0].enum_.literals.len);
    try std.testing.expectEqual(@as(usize, 2), module.definitions[1].union_.cases.len);
    try std.testing.expectEqual(@as(usize, 3), module.definitions[2].bitmask.flags.len);
    try std.testing.expectEqual(@as(usize, 4), module.definitions[3].bitset.fields.len);
    try std.testing.expectEqual(@as(usize, 0), module.definitions[3].bitset.fields[2].names.len);
    try std.testing.expectEqual(@as(usize, 2), module.definitions[3].bitset.fields[3].names.len);
    try std.testing.expect(std.meta.activeTag(module.definitions[4].typedef.type_spec.*) == .sequence);
}

test "parser reports unsupported constructs with a position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    try std.testing.expectError(error.InvalidIdl, parse(arena.allocator(), "struct A : B { long x; };", &diagnostics));
    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try std.testing.expectEqual(@as(u32, 1), diagnostics.items[0].line);
}

test "parser accepts forward declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const file = try parse(arena.allocator(), "struct Node; struct Node { long value; };", &diagnostics);
    try std.testing.expectEqual(@as(usize, 1), file.definitions.len);
}

test "parser concatenates adjacent string literals in annotations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const file = try parse(
        arena.allocator(),
        \\module demo {
        \\  @verbatim (language="comment", text=
        \\    "line one" "\n"
        \\    "line two")
        \\  struct S { long map; long sequence; };
        \\};
    ,
        &diagnostics,
    );
    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
    const struct_def = file.definitions[0].module.definitions[0].struct_;
    try std.testing.expectEqualStrings("verbatim", struct_def.annotations[0].name);
    try std.testing.expectEqual(@as(usize, 2), struct_def.annotations[0].args.len);
    try std.testing.expectEqualStrings("line one\nline two", struct_def.annotations[0].args[1].value.string);
    // IDL keywords are accepted as member names, as rosidl emits them.
    try std.testing.expectEqualStrings("map", struct_def.members[0].declarators[0].name);
    try std.testing.expectEqualStrings("sequence", struct_def.members[1].declarators[0].name);
}
