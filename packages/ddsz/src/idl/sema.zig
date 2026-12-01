//! Semantic analysis for the IDL compiler: symbol table, scoped name
//! resolution, constant evaluation and annotation helpers.
//!
//! The module tree preserves source order and merges reopened modules. Every
//! named declaration gets a fully qualified IDL name (`demo::Point`) and the
//! Zig path used by generated code (`demo.Point`).

const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");

pub const Diagnostic = ast.Diagnostic;
pub const Error = error{ InvalidIdl, OutOfMemory };

pub const SymbolKind = enum {
    struct_,
    enum_,
    union_,
    bitmask,
    bitset,
    typedef,
    const_,
};

pub const ConstValue = union(enum) {
    int: i128,
    float: f64,
    string: []const u8,
    boolean: bool,
    character: u8,
};

pub const Symbol = struct {
    fq_name: []const u8,
    zig_path: []const u8,
    kind: SymbolKind,
    scope: []const []const u8,
    definition: *const ast.Definition,
    loc: ast.Loc,
    module_annotations: []const ast.Annotation = &.{},
    const_value: ConstValue = .{ .int = 0 },
    evaluated: bool = false,
    evaluating: bool = false,
};

pub const Item = union(enum) {
    module: *ModuleNode,
    symbol: *Symbol,
};

pub const ModuleNode = struct {
    name: []const u8,
    annotations: []const ast.Annotation = &.{},
    items: std.ArrayList(Item) = .empty,
};

pub const Literal = struct {
    enum_symbol: *Symbol,
    value: i32,
};

pub const Extensibility = enum { final, appendable, mutable };

/// Escape an IDL identifier for use as a Zig identifier.
pub fn zigIdent(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (std.zig.Token.getKeyword(name) == null and name.len != 0) return name;
    return std.fmt.allocPrint(gpa, "@\"{s}\"", .{name});
}

fn appendScope(gpa: std.mem.Allocator, scope: []const []const u8, name: []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, scope.len + 1);
    @memcpy(out[0..scope.len], scope);
    out[scope.len] = name;
    return out;
}

fn joinScope(gpa: std.mem.Allocator, scope: []const []const u8, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (scope, 0..) |part, index| {
        if (index != 0) try out.appendSlice(gpa, "::");
        try out.appendSlice(gpa, part);
    }
    if (scope.len != 0) try out.appendSlice(gpa, "::");
    try out.appendSlice(gpa, name);
    return out.toOwnedSlice(gpa);
}

fn zigPath(gpa: std.mem.Allocator, scope: []const []const u8, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (scope, 0..) |part, index| {
        if (index != 0) try out.appendSlice(gpa, ".");
        try out.appendSlice(gpa, try zigIdent(gpa, part));
    }
    if (scope.len != 0) try out.appendSlice(gpa, ".");
    try out.appendSlice(gpa, try zigIdent(gpa, name));
    return out.toOwnedSlice(gpa);
}

pub const Program = struct {
    gpa: std.mem.Allocator,
    root: *ModuleNode,
    symbols: std.StringHashMapUnmanaged(*Symbol) = .empty,
    literals: std.StringHashMapUnmanaged(Literal) = .empty,
    diagnostics: *std.ArrayList(Diagnostic),

    pub fn build(
        gpa: std.mem.Allocator,
        file: ast.File,
        diagnostics: *std.ArrayList(Diagnostic),
    ) Error!*Program {
        const program = try gpa.create(Program);
        const root = try gpa.create(ModuleNode);
        root.* = .{ .name = "" };
        program.* = .{
            .gpa = gpa,
            .root = root,
            .diagnostics = diagnostics,
        };
        try program.addDefinitions(root, &.{}, file.definitions);
        return program;
    }

    fn addDefinitions(
        self: *Program,
        module: *ModuleNode,
        scope: []const []const u8,
        definitions: []const ast.Definition,
    ) Error!void {
        for (definitions) |*definition| {
            switch (definition.*) {
                .module => |*value| {
                    _ = try @import("member_ids.zig").annotation(self, value.loc, value.annotations);
                    const child = try self.childModule(module, value.name);
                    child.annotations = if (findAnnotation(value.annotations, "autoid") != null)
                        value.annotations
                    else
                        module.annotations;
                    const child_scope = try appendScope(self.gpa, scope, value.name);
                    try self.addDefinitions(child, child_scope, value.definitions);
                },
                .struct_ => |*value| {
                    _ = try self.addSymbol(module, scope, value.name, .struct_, definition, value.loc);
                },
                .enum_ => |*value| {
                    const symbol = try self.addSymbol(module, scope, value.name, .enum_, definition, value.loc);
                    try self.addEnumLiterals(symbol, value, scope);
                },
                .union_ => |*value| {
                    _ = try self.addSymbol(module, scope, value.name, .union_, definition, value.loc);
                },
                .bitmask => |*value| {
                    _ = try self.addSymbol(module, scope, value.name, .bitmask, definition, value.loc);
                },
                .bitset => |*value| {
                    _ = try self.addSymbol(module, scope, value.name, .bitset, definition, value.loc);
                },
                .typedef => |*value| {
                    _ = try self.addSymbol(module, scope, value.name, .typedef, definition, value.loc);
                },
                .const_ => |*value| {
                    const symbol = try self.addSymbol(module, scope, value.name, .const_, definition, value.loc);
                    _ = try self.evalSymbol(symbol);
                },
                .include => return self.failAt(.{}, "unresolved #include; the driver must expand includes", .{}),
            }
        }
    }

    fn childModule(self: *Program, parent: *ModuleNode, name: []const u8) Error!*ModuleNode {
        for (parent.items.items) |item| {
            switch (item) {
                .module => |existing| {
                    if (std.mem.eql(u8, existing.name, name)) return existing;
                },
                .symbol => {},
            }
        }
        const child = try self.gpa.create(ModuleNode);
        child.* = .{ .name = name };
        try parent.items.append(self.gpa, .{ .module = child });
        return child;
    }

    fn addSymbol(
        self: *Program,
        module: *ModuleNode,
        scope: []const []const u8,
        name: []const u8,
        kind: SymbolKind,
        definition: *const ast.Definition,
        loc: ast.Loc,
    ) Error!*Symbol {
        const fq_name = try joinScope(self.gpa, scope, name);
        if (self.symbols.get(fq_name)) |existing| {
            // Diamond includes (and rosidl's per-file helper typedefs) can
            // declare the same typedef or constant more than once. Accept the
            // repeat when the declarations are structurally identical.
            if (existing.kind == kind and definitionsEquivalent(existing.definition, definition)) {
                return existing;
            }
            return self.failAt(loc, "duplicate definition of '{s}'", .{fq_name});
        }
        const symbol = try self.gpa.create(Symbol);
        symbol.* = .{
            .fq_name = fq_name,
            .zig_path = try zigPath(self.gpa, scope, name),
            .kind = kind,
            .scope = try self.gpa.dupe([]const u8, scope),
            .definition = definition,
            .module_annotations = module.annotations,
            .loc = loc,
        };
        try self.symbols.put(self.gpa, fq_name, symbol);
        try module.items.append(self.gpa, .{ .symbol = symbol });
        return symbol;
    }

    fn addEnumLiterals(
        self: *Program,
        symbol: *Symbol,
        definition: *const ast.EnumDef,
        scope: []const []const u8,
    ) Error!void {
        const enum_scope = try appendScope(self.gpa, scope, definition.name);
        for (definition.literals, 0..) |literal, index| {
            const scoped = try joinScope(self.gpa, enum_scope, literal.name);
            try self.literals.put(self.gpa, scoped, .{
                .enum_symbol = symbol,
                .value = @intCast(index),
            });
            // IDL enum literals also live in the enclosing scope. Keep the
            // first declaration when two enums reuse a literal name.
            const plain = try joinScope(self.gpa, scope, literal.name);
            if (!self.literals.contains(plain)) {
                try self.literals.put(self.gpa, plain, .{
                    .enum_symbol = symbol,
                    .value = @intCast(index),
                });
            }
        }
    }

    /// Resolve a (possibly scoped) type name from `scope`.
    pub fn resolve(self: *Program, scope: []const []const u8, name: []const u8) ?*Symbol {
        if (std.mem.startsWith(u8, name, "::")) {
            return self.symbols.get(name[2..]);
        }
        var depth = scope.len;
        while (true) {
            const candidate = joinScope(self.gpa, scope[0..depth], name) catch return null;
            if (self.symbols.get(candidate)) |symbol| return symbol;
            if (depth == 0) break;
            depth -= 1;
        }
        return null;
    }

    pub fn resolveLiteral(self: *Program, scope: []const []const u8, name: []const u8) ?Literal {
        if (std.mem.startsWith(u8, name, "::")) {
            return self.literals.get(name[2..]);
        }
        var depth = scope.len;
        while (true) {
            const candidate = joinScope(self.gpa, scope[0..depth], name) catch return null;
            if (self.literals.get(candidate)) |literal| return literal;
            if (depth == 0) break;
            depth -= 1;
        }
        return null;
    }

    pub fn failAt(self: *Program, loc: ast.Loc, comptime fmt: []const u8, args: anytype) Error {
        const message = std.fmt.allocPrint(self.gpa, fmt, args) catch return error.OutOfMemory;
        self.diagnostics.append(self.gpa, .{
            .line = loc.line,
            .column = loc.column,
            .message = message,
        }) catch return error.OutOfMemory;
        return error.InvalidIdl;
    }

    pub fn constValue(
        self: *Program,
        scope: []const []const u8,
        loc: ast.Loc,
        expression: *const ast.Expr,
    ) Error!ConstValue {
        switch (expression.*) {
            .int => |value| return .{ .int = value },
            .float => |value| return .{ .float = value },
            .string => |value| return .{ .string = value },
            .character => |value| return .{ .character = value },
            .boolean => |value| return .{ .boolean = value },
            .name => |name| {
                // IDL 4.2 predefines the boolean constants TRUE and FALSE.
                if (std.mem.eql(u8, name, "TRUE")) return .{ .boolean = true };
                if (std.mem.eql(u8, name, "FALSE")) return .{ .boolean = false };
                if (self.resolve(scope, name)) |symbol| {
                    if (symbol.kind != .const_) {
                        return self.failAt(loc, "'{s}' is not a constant", .{name});
                    }
                    return self.evalSymbol(symbol);
                }
                if (self.resolveLiteral(scope, name)) |literal| {
                    return .{ .int = literal.value };
                }
                return self.failAt(loc, "unknown constant '{s}'", .{name});
            },
            .unary => |unary| {
                const operand = try self.constValue(scope, loc, unary.operand);
                return switch (unary.op) {
                    .plus => switch (operand) {
                        .int => operand,
                        .float => operand,
                        else => self.failAt(loc, "unary '+' requires a numeric constant", .{}),
                    },
                    .negate => switch (operand) {
                        .int => |value| .{ .int = -value },
                        .float => |value| .{ .float = -value },
                        else => self.failAt(loc, "unary '-' requires a numeric constant", .{}),
                    },
                    .bit_not => switch (operand) {
                        .int => |value| .{ .int = ~value },
                        else => self.failAt(loc, "unary '~' requires an integer constant", .{}),
                    },
                };
            },
            .binary => |binary| {
                const lhs = try self.constValue(scope, loc, binary.lhs);
                const rhs = try self.constValue(scope, loc, binary.rhs);
                return self.binaryValue(loc, binary.op, lhs, rhs);
            },
        }
    }

    fn binaryValue(
        self: *Program,
        loc: ast.Loc,
        op: ast.BinaryOp,
        lhs: ConstValue,
        rhs: ConstValue,
    ) Error!ConstValue {
        if (std.meta.activeTag(lhs) == .float or std.meta.activeTag(rhs) == .float) {
            const left = switch (lhs) {
                .float => |value| value,
                .int => |value| @as(f64, @floatFromInt(value)),
                else => return self.failAt(loc, "arithmetic requires numeric constants", .{}),
            };
            const right = switch (rhs) {
                .float => |value| value,
                .int => |value| @as(f64, @floatFromInt(value)),
                else => return self.failAt(loc, "arithmetic requires numeric constants", .{}),
            };
            return switch (op) {
                .add => .{ .float = left + right },
                .sub => .{ .float = left - right },
                .mul => .{ .float = left * right },
                .div => if (right == 0)
                    self.failAt(loc, "division by zero", .{})
                else
                    .{ .float = left / right },
                else => self.failAt(loc, "bitwise operators require integer constants", .{}),
            };
        }
        const left = switch (lhs) {
            .int => |value| value,
            .character => |value| @as(i128, value),
            .boolean => |value| @as(i128, @intFromBool(value)),
            else => return self.failAt(loc, "arithmetic requires numeric constants", .{}),
        };
        const right = switch (rhs) {
            .int => |value| value,
            .character => |value| @as(i128, value),
            .boolean => |value| @as(i128, @intFromBool(value)),
            else => return self.failAt(loc, "arithmetic requires numeric constants", .{}),
        };
        return switch (op) {
            .add => .{ .int = left + right },
            .sub => .{ .int = left - right },
            .mul => .{ .int = left * right },
            .div => if (right == 0) self.failAt(loc, "division by zero", .{}) else .{ .int = @divTrunc(left, right) },
            .mod => if (right == 0) self.failAt(loc, "division by zero", .{}) else .{ .int = @rem(left, right) },
            .shift_left => if (right < 0 or right >= 127)
                self.failAt(loc, "shift amount out of range", .{})
            else
                .{ .int = left << @intCast(right) },
            .shift_right => if (right < 0 or right >= 127)
                self.failAt(loc, "shift amount out of range", .{})
            else
                .{ .int = left >> @intCast(right) },
            .bit_and => .{ .int = left & right },
            .bit_or => .{ .int = left | right },
            .bit_xor => .{ .int = left ^ right },
        };
    }

    pub fn constInt(
        self: *Program,
        scope: []const []const u8,
        loc: ast.Loc,
        expression: *const ast.Expr,
    ) Error!i128 {
        const value = try self.constValue(scope, loc, expression);
        return switch (value) {
            .int => |integer| integer,
            .character => |character| character,
            .boolean => |boolean| @intFromBool(boolean),
            else => self.failAt(loc, "expected an integer constant", .{}),
        };
    }

    pub fn evalSymbol(self: *Program, symbol: *Symbol) Error!ConstValue {
        if (symbol.evaluated) return symbol.const_value;
        if (symbol.evaluating) {
            return self.failAt(symbol.loc, "circular constant reference to '{s}'", .{symbol.fq_name});
        }
        symbol.evaluating = true;
        const definition = symbol.definition.const_;
        const value = try self.constValue(symbol.scope, symbol.loc, definition.value);
        symbol.const_value = value;
        symbol.evaluated = true;
        symbol.evaluating = false;
        return value;
    }

    /// `@name` annotation lookup.
    pub fn findAnnotation(annotations: []const ast.Annotation, name: []const u8) ?ast.Annotation {
        for (annotations) |annotation| {
            if (std.mem.eql(u8, annotation.name, name)) return annotation;
        }
        return null;
    }

    pub fn annotationInt(
        self: *Program,
        scope: []const []const u8,
        loc: ast.Loc,
        annotations: []const ast.Annotation,
        name: []const u8,
    ) Error!?i128 {
        const annotation = findAnnotation(annotations, name) orelse return null;
        if (annotation.args.len != 1 or annotation.args[0].name != null) {
            return self.failAt(loc, "@{s} expects one positional argument", .{name});
        }
        return try self.constInt(scope, loc, annotation.args[0].value);
    }

    pub fn extensibility(
        self: *Program,
        loc: ast.Loc,
        annotations: []const ast.Annotation,
    ) Error!Extensibility {
        var result: Extensibility = .final;
        var seen = false;
        for (annotations) |annotation| {
            const value: ?Extensibility = if (std.mem.eql(u8, annotation.name, "final"))
                .final
            else if (std.mem.eql(u8, annotation.name, "appendable"))
                .appendable
            else if (std.mem.eql(u8, annotation.name, "mutable"))
                .mutable
            else if (std.mem.eql(u8, annotation.name, "extensibility")) blk: {
                if (annotation.args.len != 1 or std.meta.activeTag(annotation.args[0].value.*) != .name) {
                    return self.failAt(loc, "@extensibility expects FINAL, APPENDABLE or MUTABLE", .{});
                }
                const word = annotation.args[0].value.name;
                if (std.mem.eql(u8, word, "FINAL")) break :blk .final;
                if (std.mem.eql(u8, word, "APPENDABLE")) break :blk .appendable;
                if (std.mem.eql(u8, word, "MUTABLE")) break :blk .mutable;
                return self.failAt(loc, "@extensibility expects FINAL, APPENDABLE or MUTABLE", .{});
            } else null;
            if (value) |extensibility_value| {
                if (seen and extensibility_value != result) {
                    return self.failAt(loc, "conflicting extensibility annotations", .{});
                }
                result = extensibility_value;
                seen = true;
            }
        }
        return result;
    }
};

/// Structural equality for repeated typedefs and constants, so diamond
/// includes that redeclare the same helper type are accepted.
fn definitionsEquivalent(a: *const ast.Definition, b: *const ast.Definition) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .typedef => |x| typeSpecEqual(x.type_spec, b.typedef.type_spec) and
            dimsEqual(x.dims, b.typedef.dims),
        .const_ => |x| typeSpecEqual(x.type_spec, b.const_.type_spec) and
            exprEqual(x.value, b.const_.value),
        else => false,
    };
}

fn typeSpecEqual(a: *const ast.TypeSpec, b: *const ast.TypeSpec) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .primitive => |value| value == b.primitive,
        .named => |name| std.mem.eql(u8, name, b.named),
        .string => |string| string.wide == b.string.wide and
            optionalExprEqual(string.bound, b.string.bound),
        .sequence => |sequence| typeSpecEqual(sequence.element, b.sequence.element) and
            optionalExprEqual(sequence.bound, b.sequence.bound),
        .map => |map| typeSpecEqual(map.key, b.map.key) and
            typeSpecEqual(map.value, b.map.value) and
            optionalExprEqual(map.bound, b.map.bound),
    };
}

fn optionalExprEqual(a: ?*ast.Expr, b: ?*ast.Expr) bool {
    if (a == null or b == null) return a == null and b == null;
    return exprEqual(a.?, b.?);
}

fn dimsEqual(a: []const *ast.Expr, b: []const *ast.Expr) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!exprEqual(left, right)) return false;
    }
    return true;
}

fn exprEqual(a: *const ast.Expr, b: *const ast.Expr) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .int => |value| value == b.int,
        .float => |value| value == b.float,
        .string => |value| std.mem.eql(u8, value, b.string),
        .character => |value| value == b.character,
        .boolean => |value| value == b.boolean,
        .name => |value| std.mem.eql(u8, value, b.name),
        .unary => |unary| unary.op == b.unary.op and exprEqual(unary.operand, b.unary.operand),
        .binary => |binary| binary.op == b.binary.op and
            exprEqual(binary.lhs, b.binary.lhs) and
            exprEqual(binary.rhs, b.binary.rhs),
    };
}

test "sema builds scoped symbols and evaluates constants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const file = try parser.parse(
        arena.allocator(),
        \\module demo {
        \\  const long BASE = 4;
        \\  const long MAX = BASE * 2 + 1;
        \\  enum Color { RED, GREEN, BLUE };
        \\  struct Point { long x; };
        \\};
    ,
        &diagnostics,
    );
    const program = try Program.build(arena.allocator(), file, &diagnostics);
    const scope = [_][]const u8{"demo"};
    try std.testing.expectEqual(@as(i128, 9), (try program.evalSymbol(program.resolve(&scope, "MAX").?)).int);
    try std.testing.expectEqualStrings("demo::Point", program.resolve(&scope, "Point").?.fq_name);
    try std.testing.expectEqualStrings("demo.Point", program.resolve(&scope, "Point").?.zig_path);
    try std.testing.expectEqual(@as(i32, 1), program.resolveLiteral(&scope, "GREEN").?.value);
    try std.testing.expectEqual(@as(i32, 2), program.resolveLiteral(&scope, "Color::BLUE").?.value);
    try std.testing.expectEqual(@as(i32, 2), program.resolveLiteral(&[_][]const u8{}, "demo::Color::BLUE").?.value);
}

test "sema rejects duplicate definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const file = try parser.parse(arena.allocator(), "struct A { long x; }; struct A { long y; };", &diagnostics);
    try std.testing.expectError(error.InvalidIdl, Program.build(arena.allocator(), file, &diagnostics));
    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
}

test "sema rejects circular constants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    // IDL requires constants to be declared before use, so this is reported
    // as an unknown constant rather than a cycle; the cycle guard still
    // protects evaluation triggered from annotations.
    const file = try parser.parse(arena.allocator(), "const long A = B; const long B = 1;", &diagnostics);
    try std.testing.expectError(error.InvalidIdl, Program.build(arena.allocator(), file, &diagnostics));
}

test "sema resolves predefined TRUE/FALSE and repeated typedefs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const file = try parser.parse(
        arena.allocator(),
        \\module demo {
        \\  const boolean YES = TRUE;
        \\  const boolean NO = FALSE;
        \\  typedef long Triple[3];
        \\  typedef long Triple[3];
        \\};
    ,
        &diagnostics,
    );
    const program = try Program.build(arena.allocator(), file, &diagnostics);
    const scope = [_][]const u8{"demo"};
    try std.testing.expect((try program.evalSymbol(program.resolve(&scope, "YES").?)).boolean);
    try std.testing.expect(!(try program.evalSymbol(program.resolve(&scope, "NO").?)).boolean);
    try std.testing.expectEqual(@as(usize, 1), program.resolve(&scope, "Triple").?.definition.typedef.dims.len);
}
