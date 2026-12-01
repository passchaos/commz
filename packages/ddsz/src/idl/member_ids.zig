//! IDL @autoid, @id and @hashid resolution for structs and unions.
const std = @import("std");
const ast = @import("ast.zig");
const sema = @import("sema.zig");
const ids = @import("../dds/xtypes/member_ids.zig");
const Error = sema.Error;

pub const Policy = enum { sequential, hash };

pub fn annotation(program: *sema.Program, loc: ast.Loc, annotations: []const ast.Annotation) Error!?Policy {
    var result: ?Policy = null;
    for (annotations) |ann| {
        if (!std.mem.eql(u8, ann.name, "autoid")) continue;
        var policy: Policy = .hash;
        if (ann.args.len != 0) {
            const expr = try argument(program, loc, ann);
            policy = switch (expr.*) {
                .name => |name| if (std.mem.eql(u8, name, "HASH"))
                    .hash
                else if (std.mem.eql(u8, name, "SEQUENTIAL"))
                    .sequential
                else
                    return program.failAt(loc, "@autoid expects HASH or SEQUENTIAL", .{}),
                else => return program.failAt(loc, "@autoid expects HASH or SEQUENTIAL", .{}),
            };
        }
        if (result != null and result.? != policy) return program.failAt(loc, "conflicting @autoid annotations", .{});
        result = policy;
    }
    return result;
}

pub fn effective(program: *sema.Program, symbol: *sema.Symbol) Error!Policy {
    const inherited = try annotation(program, symbol.loc, symbol.module_annotations) orelse .sequential;
    const annotations = switch (symbol.kind) {
        .struct_ => symbol.definition.struct_.annotations,
        .union_ => symbol.definition.union_.annotations,
        else => &.{},
    };
    return try annotation(program, symbol.loc, annotations) orelse inherited;
}

fn argument(program: *sema.Program, loc: ast.Loc, ann: ast.Annotation) Error!*const ast.Expr {
    if (ann.args.len != 1 or (ann.args[0].name != null and !std.mem.eql(u8, ann.args[0].name.?, "value"))) {
        return program.failAt(loc, "@{s} expects one value argument", .{ann.name});
    }
    return ann.args[0].value;
}

const Builder = struct {
    program: *sema.Program,
    symbol: *sema.Symbol,
    policy: Policy,
    values: std.ArrayList(u32) = .empty,
    seen: std.AutoHashMapUnmanaged(u32, void) = .empty,
    explicit: bool = false,

    fn deinit(self: *Builder) void {
        self.values.deinit(self.program.gpa);
        self.seen.deinit(self.program.gpa);
    }

    fn append(self: *Builder, loc: ast.Loc, annotations: []const ast.Annotation, declarators: []const ast.Declarator) Error!void {
        var explicit_id: ?u32 = null;
        var kind: ?bool = null;
        for (annotations) |ann| {
            const is_hash = std.mem.eql(u8, ann.name, "hashid");
            if (!is_hash and !std.mem.eql(u8, ann.name, "id")) continue;
            if (declarators.len != 1) return self.program.failAt(loc, "@{s} requires a single declarator", .{ann.name});
            if (kind != null and kind.? != is_hash) return self.program.failAt(loc, "@id conflicts with @hashid", .{});
            var value: u32 = undefined;
            if (is_hash) {
                var text = declarators[0].name;
                if (ann.args.len != 0) {
                    const expr = try argument(self.program, loc, ann);
                    text = switch (try self.program.constValue(self.symbol.scope, loc, expr)) {
                        .string => |string| string,
                        else => return self.program.failAt(loc, "@hashid expects a string argument", .{}),
                    };
                }
                value = ids.hash(text);
            } else {
                const raw = try self.program.constInt(self.symbol.scope, loc, try argument(self.program, loc, ann));
                if (raw < 0 or raw > ids.mask) return self.program.failAt(loc, "member id out of range", .{});
                value = @intCast(raw);
            }
            if (explicit_id != null and explicit_id.? != value) return self.program.failAt(loc, "conflicting member id annotations", .{});
            explicit_id = value;
            kind = is_hash;
        }
        self.explicit = self.explicit or explicit_id != null;
        for (declarators) |declarator| {
            const value = explicit_id orelse switch (self.policy) {
                .hash => ids.hash(declarator.name),
                .sequential => if (self.values.getLastOrNull()) |last| (last + 1) & ids.mask else 0,
            };
            if (self.seen.contains(value)) return self.program.failAt(loc, "duplicate member id {d}", .{value});
            try self.seen.put(self.program.gpa, value, {});
            try self.values.append(self.program.gpa, value);
        }
    }
};

/// Null means the implicit sequential ids suffice. Returned ids follow IDL
/// declaration order, including non-serialized members.
pub fn resolve(program: *sema.Program, symbol: *sema.Symbol) Error!?[]const u32 {
    var builder = Builder{ .program = program, .symbol = symbol, .policy = try effective(program, symbol) };
    defer builder.deinit();
    switch (symbol.kind) {
        .struct_ => for (symbol.definition.struct_.members) |member| {
            try builder.append(member.loc, member.annotations, member.declarators);
        },
        .union_ => for (symbol.definition.union_.cases) |case| {
            try builder.append(case.loc, case.annotations, &.{case.declarator});
        },
        else => unreachable,
    }
    if (!builder.explicit and builder.policy == .sequential) return null;
    return try builder.values.toOwnedSlice(program.gpa);
}

pub const HashId = struct { name: []const u8, value: []const u8 };

pub fn hashAnnotations(program: *sema.Program, symbol: *sema.Symbol) Error![]const HashId {
    var result: std.ArrayList(HashId) = .empty;
    switch (symbol.kind) {
        .struct_ => for (symbol.definition.struct_.members) |member| {
            if (sema.Program.findAnnotation(member.annotations, "hashid")) |ann| {
                try result.append(program.gpa, .{ .name = member.declarators[0].name, .value = try hashText(program, symbol, member.loc, ann) });
            }
        },
        .union_ => for (symbol.definition.union_.cases) |case| {
            if (sema.Program.findAnnotation(case.annotations, "hashid")) |ann| {
                try result.append(program.gpa, .{ .name = case.declarator.name, .value = try hashText(program, symbol, case.loc, ann) });
            }
        },
        else => unreachable,
    }
    return result.toOwnedSlice(program.gpa);
}

fn hashText(program: *sema.Program, symbol: *sema.Symbol, loc: ast.Loc, ann: ast.Annotation) Error![]const u8 {
    if (ann.args.len == 0) return "";
    return switch (try program.constValue(symbol.scope, loc, try argument(program, loc, ann))) {
        .string => |value| value,
        else => return program.failAt(loc, "@hashid expects a string argument", .{}),
    };
}

fn check(source: []const u8, expected: ?[]const u32, policy: Policy) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var diagnostics: std.ArrayList(ast.Diagnostic) = .empty;
    const file = try @import("parser.zig").parse(gpa, source, &diagnostics);
    const program = try sema.Program.build(gpa, file, &diagnostics);
    const symbol = program.resolve(&.{}, "S") orelse program.resolve(&.{"m"}, "S").?;
    try std.testing.expectEqual(policy, try effective(program, symbol));
    const actual = try resolve(program, symbol);
    if (expected) |values| {
        try std.testing.expectEqualSlices(u32, values, actual.?);
    } else try std.testing.expect(actual == null);
}

test "member ids match CycloneDDS struct and union annotation cases" {
    try check("struct S { char c; char d; };", null, .sequential);
    try check("struct S { @id(456) char c; char d; };", &.{ 456, 457 }, .sequential);
    try check("@autoid struct S { char c; char d; };", &.{ 0x00088a4a, 0x01e07782 }, .hash);
    try check("@autoid(HASH) struct S { char c, d; char e; };", &.{ 0x00088a4a, 0x01e07782, 0x071767e1 }, .hash);
    try check("@autoid(SEQUENTIAL) struct S { @hashid char c; char d; };", &.{ 0x00088a4a, 0x00088a4b }, .sequential);
    try check("@autoid(HASH) struct S { @id(123) char c; char d; };", &.{ 123, 0x01e07782 }, .hash);
    try check("struct S { @id(268435455) char c; char d; };", &.{ 268435455, 0 }, .sequential);
    try check("struct S { @hashid(value=\"c\") char renamed; char d; };", &.{ 0x00088a4a, 0x00088a4b }, .sequential);
    try check("@autoid(value=HASH) union S switch(long) { case 1: char c; default: string s; };", &.{ 0x00088a4a, 0x0cc0c703 }, .hash);
    try check("union S switch(long) { case 1: @id(123) char c; default: char l; };", &.{ 123, 124 }, .sequential);
    try check("union S switch(long) { @id(123) case 1: char c; default: char l; };", &.{ 123, 124 }, .sequential);
}

test "module autoid inherits and local annotations override" {
    try check("@autoid module m { struct S { char c; }; };", &.{0x00088a4a}, .hash);
    try check("@autoid module m { @autoid(SEQUENTIAL) struct S { char c; }; };", null, .sequential);
    try check("@autoid module outer { @autoid(SEQUENTIAL) module m { struct T { char c; }; }; }; struct S { char c; };", null, .sequential);
    try check("@autoid(SEQUENTIAL) @autoid(SEQUENTIAL) struct S { char c; };", null, .sequential);
    try check("@autoid module m { struct S { char c; }; }; @autoid(SEQUENTIAL) module m { struct T { char c; }; };", &.{0x00088a4a}, .hash);
}

test "invalid member annotations fail instead of silently changing ids" {
    const sources = [_][]const u8{
        "@autoid @autoid(SEQUENTIAL) struct S { char c; };",
        "@autoid(UNKNOWN) struct S { char c; };",
        "@autoid(HASH) struct S { char c; @hashid(\"c\") char d; };",
        "struct S { @id(456) char c; char d; @id(457) char e; };",
        "struct S { @id(-1) char c; };",
        "struct S { @id(268435456) char c; };",
        "struct S { @hashid(123) char c; };",
        "struct S { @hashid char c, d; };",
        "struct S { @id(1) @hashid char c; };",
        "struct S { @id(1) @id(2) char c; };",
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var diagnostics: std.ArrayList(ast.Diagnostic) = .empty;
        const file = try @import("parser.zig").parse(arena.allocator(), source, &diagnostics);
        const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
        try std.testing.expectError(error.InvalidIdl, resolve(program, program.resolve(&.{}, "S").?));
        try std.testing.expect(diagnostics.items.len > 0);
    }
}
