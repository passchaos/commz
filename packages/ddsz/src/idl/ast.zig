//! Abstract syntax tree for the IDL subset accepted by `ddsz-idlc`.
//!
//! Nodes are arena-allocated by the parser; every pointer is owned by the
//! compilation arena and stays valid until the generated source is produced.

const std = @import("std");

/// Source position of a declaration, used for diagnostics.
pub const Loc = struct {
    line: u32 = 0,
    column: u32 = 0,
};

pub const Diagnostic = struct {
    line: u32,
    column: u32,
    message: []const u8,
};

pub const Annotation = struct {
    name: []const u8,
    args: []const Arg = &.{},
};

pub const Arg = struct {
    name: ?[]const u8 = null,
    value: *Expr,
};

pub const Expr = union(enum) {
    int: i128,
    float: f64,
    string: []const u8,
    character: u8,
    boolean: bool,
    /// Scoped identifier (`Color::RED`, `demo::MAX_SIZE`).
    name: []const u8,
    unary: Unary,
    binary: Binary,
};

pub const UnaryOp = enum { negate, plus, bit_not };

pub const Unary = struct {
    op: UnaryOp,
    operand: *Expr,
};

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    shift_left,
    shift_right,
    bit_and,
    bit_or,
    bit_xor,
};

pub const Binary = struct {
    op: BinaryOp,
    lhs: *Expr,
    rhs: *Expr,
};

pub const Primitive = enum {
    boolean,
    char,
    wchar,
    octet,
    int8,
    uint8,
    int16,
    uint16,
    int32,
    uint32,
    int64,
    uint64,
    float32,
    float64,
    float128,
};

pub const StringType = struct {
    wide: bool,
    bound: ?*Expr = null,
};

pub const SequenceType = struct {
    element: *TypeSpec,
    bound: ?*Expr = null,
};

pub const MapType = struct {
    key: *TypeSpec,
    value: *TypeSpec,
    bound: ?*Expr = null,
};

pub const TypeSpec = union(enum) {
    primitive: Primitive,
    named: []const u8,
    string: StringType,
    sequence: SequenceType,
    map: MapType,
};

pub const Declarator = struct {
    loc: Loc = .{},
    name: []const u8,
    /// Array dimensions in source order: `long x[2][3]` has dims `{2, 3}`.
    dims: []const *Expr = &.{},
};

pub const Member = struct {
    loc: Loc = .{},
    annotations: []const Annotation = &.{},
    type_spec: *TypeSpec,
    declarators: []const Declarator,
};

pub const StructDef = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
    members: []const Member,
};

pub const EnumLiteral = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
};

pub const EnumDef = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
    literals: []const EnumLiteral,
};

pub const UnionCase = struct {
    loc: Loc = .{},
    annotations: []const Annotation = &.{},
    /// Case labels; empty when `is_default` is true.
    labels: []const *Expr = &.{},
    is_default: bool = false,
    type_spec: *TypeSpec,
    declarator: Declarator,
};

pub const UnionDef = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
    discriminator: *TypeSpec,
    cases: []const UnionCase,
};

pub const BitmaskDef = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
    flags: []const []const u8,
};

pub const Bitfield = struct {
    loc: Loc = .{},
    bits: *Expr,
    /// Explicit holder type (`bitfield<12, short>`); null selects the
    /// fastddsgen default for the width.
    holder: ?*TypeSpec = null,
    names: []const []const u8,
};

pub const BitsetDef = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
    fields: []const Bitfield,
};

pub const TypedefDef = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
    type_spec: *TypeSpec,
    dims: []const *Expr = &.{},
};

pub const ConstDef = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
    type_spec: *TypeSpec,
    value: *Expr,
};

pub const ModuleDef = struct {
    loc: Loc = .{},
    name: []const u8,
    annotations: []const Annotation = &.{},
    definitions: []const Definition,
};

pub const IncludeDef = struct {
    loc: Loc = .{},
    path: []const u8,
    system: bool,
};

pub const Definition = union(enum) {
    module: ModuleDef,
    struct_: StructDef,
    enum_: EnumDef,
    union_: UnionDef,
    bitmask: BitmaskDef,
    bitset: BitsetDef,
    typedef: TypedefDef,
    const_: ConstDef,
    include: IncludeDef,
};

pub const File = struct {
    definitions: []const Definition,
};
