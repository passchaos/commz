//! XTypes 1.3 type information.
//!
//! The type discovery protocol identifies a type by a 14-byte hash of its
//! XCDR2-serialized TypeObject. This module builds the minimal TypeObject for
//! a final Zig struct and wraps it in a `TypeInformation` (the payload of
//! `PID_TYPE_INFORMATION`), and parses the type identifiers peers advertise.
//!
//! Only final structs whose members are primitives, strings, or collections of
//! those are supported; anything else returns `null` so the endpoint falls
//! back to type-name matching instead of advertising a wrong type object.

const std = @import("std");
pub const complete_to_minimal = @import("xtypes/complete_to_minimal.zig");
pub const member_ids = @import("xtypes/member_ids.zig");
const cdr = @import("../cdr.zig");

test {
    _ = @import("xtypes/autoid_tests.zig");
    _ = @import("xtypes/complete_to_minimal_tests.zig");
    _ = @import("xtypes/scc_tests.zig");
    _ = @import("xtypes/scc_wire_tests.zig");
    _ = @import("xtypes/annotations_tests.zig");
}

// Equivalence kinds.
pub const EK_MINIMAL: u8 = 0xF1;
pub const EK_COMPLETE: u8 = 0xF2;
pub const EK_BOTH: u8 = 0xF3;

// Type kinds.
pub const TK_NONE: u8 = 0x00;
pub const TK_BOOLEAN: u8 = 0x01;
pub const TK_BYTE: u8 = 0x02;
pub const TK_INT16: u8 = 0x03;
pub const TK_INT32: u8 = 0x04;
pub const TK_INT64: u8 = 0x05;
pub const TK_UINT16: u8 = 0x06;
pub const TK_UINT32: u8 = 0x07;
pub const TK_UINT64: u8 = 0x08;
pub const TK_FLOAT32: u8 = 0x09;
pub const TK_FLOAT64: u8 = 0x0A;
pub const TK_FLOAT128: u8 = 0x0B;
pub const TK_INT8: u8 = 0x0C;
pub const TK_UINT8: u8 = 0x0D;
pub const TK_CHAR8: u8 = 0x10;
pub const TK_CHAR16: u8 = 0x11;
pub const TK_STRING8: u8 = 0x20;
pub const TK_STRING16: u8 = 0x21;
pub const TK_ENUM: u8 = 0x40;
pub const TK_BITMASK: u8 = 0x41;
pub const TK_BITSET: u8 = 0x53;
pub const TK_ALIAS: u8 = 0x30;
pub const TK_UNION: u8 = 0x52;
pub const TK_STRUCTURE: u8 = 0x51;
pub const TK_ANNOTATION: u8 = 0x50;

// Type identifier kinds for plain collections and strings.
pub const TI_STRING8_SMALL: u8 = 0x70;
pub const TI_STRING8_LARGE: u8 = 0x71;
pub const TI_STRING16_SMALL: u8 = 0x72;
pub const TI_STRING16_LARGE: u8 = 0x73;
pub const TI_PLAIN_SEQUENCE_SMALL: u8 = 0x80;
pub const TI_PLAIN_SEQUENCE_LARGE: u8 = 0x81;
pub const TI_PLAIN_ARRAY_SMALL: u8 = 0x90;
pub const TI_PLAIN_ARRAY_LARGE: u8 = 0x91;
pub const TI_PLAIN_MAP_SMALL: u8 = 0xA0;
pub const TI_PLAIN_MAP_LARGE: u8 = 0xA1;
pub const TI_STRONGLY_CONNECTED_COMPONENT: u8 = 0xB0;

// Struct type flags.
pub const IS_FINAL: u16 = 1 << 0;
pub const IS_APPENDABLE: u16 = 1 << 1;
pub const IS_MUTABLE: u16 = 1 << 2;
/// Struct and union members use XTypes `@autoid(HASH)` identifiers.
pub const IS_AUTOID_HASH: u16 = 1 << 4;

// Struct member flags.
pub const TRY_CONSTRUCT1: u16 = 1 << 0;
pub const IS_OPTIONAL: u16 = 1 << 3;
pub const IS_MUST_UNDERSTAND: u16 = 1 << 4;
pub const IS_KEY: u16 = 1 << 5;
pub const IS_DEFAULT: u16 = 1 << 6;

/// TypeInformation member ids (XTypes `TypeInformation`).
const TYPE_INFO_MINIMAL_ID: u32 = 0x1001;
const TYPE_INFO_COMPLETE_ID: u32 = 0x1002;

pub const Built = struct {
    bytes: [2048]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Built) []const u8 {
        return self.bytes[0..self.len];
    }
};

const Builder = struct {
    out: Built = .{},

    fn padTo(self: *Builder, n: usize) void {
        while (self.out.len % n != 0) {
            self.out.bytes[self.out.len] = 0;
            self.out.len += 1;
        }
    }

    fn putU8(self: *Builder, value: u8) void {
        self.out.bytes[self.out.len] = value;
        self.out.len += 1;
    }

    fn putU16(self: *Builder, value: u16) void {
        self.padTo(2);
        std.mem.writeInt(u16, self.out.bytes[self.out.len..][0..2], value, .little);
        self.out.len += 2;
    }

    fn putU32(self: *Builder, value: u32) void {
        self.padTo(4);
        std.mem.writeInt(u32, self.out.bytes[self.out.len..][0..4], value, .little);
        self.out.len += 4;
    }

    fn putI32(self: *Builder, value: i32) void {
        self.putU32(@bitCast(value));
    }

    fn reserveU32(self: *Builder) usize {
        self.padTo(4);
        const at = self.out.len;
        self.out.len += 4;
        return at;
    }

    fn patchU32(self: *Builder, at: usize, value: u32) void {
        std.mem.writeInt(u32, self.out.bytes[at..][0..4], value, .little);
    }

    fn putBytes(self: *Builder, value: []const u8) void {
        @memcpy(self.out.bytes[self.out.len..][0..value.len], value);
        self.out.len += value.len;
    }
};

fn isKeyField(comptime key_fields: []const []const u8, comptime name: []const u8) bool {
    inline for (key_fields) |key| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn nameHash(name: []const u8) [4]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(name, &digest, .{});
    return digest[0..4].*;
}

/// Upper bound on the number of distinct struct types (root plus nested) in
/// one XTypes registration.
pub const MAX_TYPE_SET = 16;

fn isNestedStruct(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (T == cdr.Str or T == cdr.WChar or T == cdr.WStr) return false;
    if (@hasDecl(T, "xtypes_string_bound")) return false;
    if (@hasDecl(T, "xtypes_sequence")) return false;
    if (@hasDecl(T, "xtypes_union")) return false;
    return true;
}

/// A tagged union or a custom union descriptor is a valid XTypes root type.
fn isUnionType(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info == .@"union") return info.@"union".tag_type != null;
    return info == .@"struct" and @hasDecl(T, "xtypes_union");
}

fn isTypeRoot(comptime T: type) bool {
    // Maps are plain collections, not topic types.
    if (@hasDecl(T, "xtypes_map")) return false;
    return isNestedStruct(T) or isUnionType(T);
}

/// IDL bitmask mapping: a packed struct whose explicit backing integer is the
/// bit bound. Fields of type `bool` are named flags; fields whose name starts
/// with `_` are reserved bits.
const BitmaskInfo = struct {
    bits: u16,
    count: u32,
};

fn bitmaskInfo(comptime T: type) ?BitmaskInfo {
    const info = @typeInfo(T);
    if (info != .@"struct") return null;
    const s = info.@"struct";
    if (s.layout != .@"packed") return null;
    const backing = s.backing_integer orelse return null;
    var count: u32 = 0;
    inline for (s.fields) |field| {
        if (field.is_comptime) continue;
        if (field.type == bool) {
            count += 1;
            continue;
        }
        if (field.name.len > 0 and field.name[0] == '_') continue;
        return null;
    }
    if (count == 0) return null;
    return .{ .bits = @intCast(@bitSizeOf(backing)), .count = count };
}

fn isBitmaskType(comptime T: type) bool {
    return bitmaskInfo(T) != null;
}

/// IDL bitset mapping. A bitset is a regular struct whose fields use the
/// bitfields' holder types (boolean, octet, short, unsigned short, ...), plus
/// an `xtypes_bitset_fields` declaration listing the bit widths in declaration
/// order. An entry with an empty name reserves bits without a struct field,
/// matching unnamed `bitfield<N>;` declarations. The wire format follows
/// fastddsgen: each named bitfield is serialized as its holder type, in
/// declaration order, with normal CDR alignment.
const BitsetFieldInfo = struct {
    name: []const u8,
    position: u16,
    bits: u8,
    holder: u8,
};

const BitsetInfo = struct {
    fields: [64]BitsetFieldInfo = undefined,
    count: usize = 0,
    bit_bound: u32 = 0,
};

fn holderKind(comptime T: type) u8 {
    return switch (@typeInfo(T)) {
        .bool => TK_BOOLEAN,
        .int => |i| switch (i.signedness) {
            .unsigned => switch (i.bits) {
                8 => TK_BYTE,
                16 => TK_UINT16,
                32 => TK_UINT32,
                64 => TK_UINT64,
                else => TK_NONE,
            },
            .signed => switch (i.bits) {
                8 => TK_CHAR8,
                16 => TK_INT16,
                32 => TK_INT32,
                64 => TK_INT64,
                else => TK_NONE,
            },
        },
        else => TK_NONE,
    };
}

const StructFieldList = struct {
    names: [64][]const u8 = undefined,
    types: [64]type = undefined,
    count: usize = 0,
};

fn structFieldList(comptime T: type) StructFieldList {
    var out = StructFieldList{};
    inline for (@typeInfo(T).@"struct".fields) |field| {
        if (field.is_comptime) continue;
        out.names[out.count] = field.name;
        out.types[out.count] = field.type;
        out.count += 1;
    }
    return out;
}

fn bitsetInfo(comptime T: type) ?BitsetInfo {
    const info = @typeInfo(T);
    if (info != .@"struct") return null;
    if (T == cdr.Str or T == cdr.WChar or T == cdr.WStr) return null;
    if (info.@"struct".layout == .@"packed") return null;
    if (!@hasDecl(T, "xtypes_bitset_fields")) return null;

    const spec = T.xtypes_bitset_fields;
    const fields = comptime structFieldList(T);
    var out = BitsetInfo{};
    var position: u32 = 0;
    var next_field: usize = 0;
    inline for (spec) |entry| {
        const bits: u16 = entry.bits;
        if (bits == 0 or bits > 64) {
            @compileError("bitset field width must be in 1..64");
        }
        if (position + bits > 0xFFFF) {
            @compileError("bitset bit bound exceeds 65535");
        }
        if (entry.name.len == 0) {
            position += bits;
            continue;
        }
        if (next_field >= fields.count) {
            @compileError("bitset field '" ++ entry.name ++ "' has no struct field");
        }
        if (!std.mem.eql(u8, fields.names[next_field], entry.name)) {
            @compileError("bitset field '" ++ entry.name ++ "' does not match struct field '" ++ fields.names[next_field] ++ "'");
        }
        const kind = holderKind(fields.types[next_field]);
        if (kind == TK_NONE) {
            @compileError("unsupported bitset holder type for field '" ++ entry.name ++ "'");
        }
        if (kind == TK_BOOLEAN) {
            if (bits != 1) @compileError("boolean bitfield must be 1 bit wide");
        } else if (bits > @bitSizeOf(fields.types[next_field])) {
            @compileError("bitfield width exceeds its holder type");
        }
        out.fields[out.count] = .{
            .name = entry.name,
            .position = @intCast(position),
            .bits = @intCast(bits),
            .holder = kind,
        };
        out.count += 1;
        next_field += 1;
        position += bits;
    }
    if (next_field != fields.count) {
        @compileError("struct field '" ++ fields.names[next_field] ++ "' is not listed in xtypes_bitset_fields");
    }
    out.bit_bound = position;
    return out;
}

/// IDL map mapping. The map is a slice of key-value entries; CDR encodes the
/// entry count followed by each key and value. `bound` 0 means unbounded.
pub const MapInfo = struct {
    key: type,
    value: type,
    bound: u32,
};

pub fn Map(comptime K: type, comptime V: type, comptime bound: u32) type {
    return struct {
        pub const Entry = struct { key: K, value: V };
        pub const xtypes_map = MapInfo{ .key = K, .value = V, .bound = bound };
        entries: []Entry,
    };
}

pub const SequenceInfo = struct {
    element: type,
    bound: u32,
};

/// IDL bounded sequence mapping. `Sequence(T, bound)` encodes exactly like a
/// slice; the bound is carried in the XTypes TypeObject.
pub fn Sequence(comptime T: type, comptime bound: u32) type {
    return struct {
        pub const xtypes_sequence = SequenceInfo{ .element = T, .bound = bound };
        items: []T,
    };
}

fn sequenceInfo(comptime T: type) ?SequenceInfo {
    if (@typeInfo(T) != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_sequence")) return null;
    return T.xtypes_sequence;
}

pub const UnionCaseInfo = struct {
    /// Payload union field name.
    field: []const u8,
    /// Case labels as discriminator values. Empty for a default member.
    labels: []const i64 = &.{},
    /// True for the IDL `default:` member.
    is_default: bool = false,
};

pub const UnionExtensibility = enum { final, appendable, mutable };

/// IDL union descriptor for unions that cannot use a Zig tagged union:
/// integer discriminators, multiple case labels per member, or `default:`.
pub const UnionInfo = struct {
    discriminator: type,
    cases: []const UnionCaseInfo,
    /// Explicit IDL type name used in complete TypeObjects.
    name: ?[]const u8 = null,
    /// IDL union extensibility.
    extensibility: UnionExtensibility = .final,
};

pub fn unionInfo(comptime T: type) ?UnionInfo {
    if (@typeInfo(T) != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_union")) return null;
    return T.xtypes_union;
}

pub fn unionPayloadType(comptime T: type) type {
    return @FieldType(T, "payload");
}

/// Numeric discriminator value used for case-label comparison.
pub fn unionDiscriminatorValue(comptime D: type, value: D) i64 {
    return switch (@typeInfo(D)) {
        .@"enum" => @intFromEnum(value),
        .int => @intCast(value),
        else => @compileError("union discriminator must be an integer or enum"),
    };
}

/// Wrap a type as a named IDL typedef. The wrapper encodes exactly like the
/// target (one field at offset zero), but its XTypes TypeObject is a TK_ALIAS
/// referring to the target, matching idlc-generated typedefs.
pub fn Alias(comptime T: type, comptime name: []const u8) type {
    return struct {
        pub const xtypes_alias_target = T;
        pub const xtypes_alias_name = name;
        value: T,
    };
}

fn aliasTarget(comptime T: type) ?type {
    const info = @typeInfo(T);
    if (info != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_alias_target")) return null;
    return T.xtypes_alias_target;
}

fn aliasName(comptime T: type) ?[]const u8 {
    const info = @typeInfo(T);
    if (info != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_alias_name")) return null;
    return T.xtypes_alias_name;
}

/// Wrap a struct as an IDL `@appendable` type. XCDR2 encodes it with a
/// delimiter header; XCDR1 ignores extensibility. The wrapper encodes exactly
/// like the inner struct otherwise.
pub fn Appendable(comptime T: type) type {
    return AppendableNamed(T, null);
}

/// `Appendable` with an explicit IDL type name, used for nested complete
/// TypeObjects.
pub fn AppendableNamed(comptime T: type, comptime name: ?[]const u8) type {
    return struct {
        pub const xtypes_extensible_inner = T;
        pub const xtypes_extensible_name = name;
        value: T,
    };
}

fn extensibleInner(comptime T: type) ?type {
    const info = @typeInfo(T);
    if (info != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_extensible_inner")) return null;
    return T.xtypes_extensible_inner;
}

fn extensibleName(comptime T: type) ?[]const u8 {
    const info = @typeInfo(T);
    if (info != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_extensible_name")) return null;
    return T.xtypes_extensible_name;
}

/// Whether `T` is an `@appendable` wrapper (XCDR2 uses delimited CDR).
pub fn isAppendable(comptime T: type) bool {
    return extensibleInner(T) != null;
}

/// Wrap a struct as an IDL `@mutable` type. XCDR2 encodes it as a parameter
/// list (PL_CDR2) with EMHEADER-tagged members; XCDR1 uses the final layout.
pub fn Mutable(comptime T: type) type {
    return MutableNamed(T, null);
}

/// `Mutable` with an explicit IDL type name, used for nested complete
/// TypeObjects.
pub fn MutableNamed(comptime T: type, comptime name: ?[]const u8) type {
    return struct {
        pub const xtypes_mutable_inner = T;
        pub const xtypes_mutable_name = name;
        value: T,
    };
}

fn mutableInner(comptime T: type) ?type {
    const info = @typeInfo(T);
    if (info != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_mutable_inner")) return null;
    return T.xtypes_mutable_inner;
}

fn mutableName(comptime T: type) ?[]const u8 {
    const info = @typeInfo(T);
    if (info != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_mutable_name")) return null;
    return T.xtypes_mutable_name;
}

/// Whether `T` is an `@mutable` wrapper (XCDR2 uses PL_CDR2).
pub fn isMutable(comptime T: type) bool {
    return mutableInner(T) != null;
}

/// Whether the type's member ids come from `@autoid(HASH)`.
pub fn usesHashAutoid(comptime T: type) bool {
    const layout = if (comptime extensibleInner(T)) |inner|
        inner
    else if (comptime mutableInner(T)) |inner|
        inner
    else
        T;
    if (@typeInfo(layout) != .@"struct" and @typeInfo(layout) != .@"union") return false;
    return member_ids.usesHash(layout);
}

/// Struct types reachable from the root in post-order (nested types first,
/// root last), deduplicated by type identity. Dependency edges are recorded so
/// `computeSccs` can group mutually recursive types.
const TypeList = struct {
    types: [MAX_TYPE_SET]type = undefined,
    count: usize = 0,
    /// DFS stack used to detect back-edges.
    visiting: [MAX_TYPE_SET]type = undefined,
    visiting_count: usize = 0,
    /// Dependency edges by type identity; mapped to `edges` after traversal.
    edge_from: [MAX_TYPE_SET * MAX_TYPE_SET]type = undefined,
    edge_to: [MAX_TYPE_SET * MAX_TYPE_SET]type = undefined,
    edge_count: usize = 0,
    /// Adjacency matrix over `types` indices.
    edges: [MAX_TYPE_SET][MAX_TYPE_SET]bool = .{.{false} ** MAX_TYPE_SET} ** MAX_TYPE_SET,
};

fn collectType(comptime T: type, list: *TypeList) bool {
    if (!collectTypeDepth(T, list, T, 0)) return false;
    for (list.edge_from[0..list.edge_count], list.edge_to[0..list.edge_count]) |from, to| {
        const from_index = typeIndex(list.*, from) orelse continue;
        const to_index = typeIndex(list.*, to) orelse continue;
        list.edges[from_index][to_index] = true;
    }
    return true;
}

fn isVisiting(comptime list: *const TypeList, comptime T: type) bool {
    for (list.visiting[0..list.visiting_count]) |existing| {
        if (existing == T) return true;
    }
    return false;
}

fn isCollected(comptime list: *const TypeList, comptime T: type) bool {
    for (list.types[0..list.count]) |existing| {
        if (existing == T) return true;
    }
    return false;
}

fn recordEdge(comptime list: *TypeList, comptime from: type, comptime to: type) void {
    if (list.edge_count == list.edge_from.len) return;
    list.edge_from[list.edge_count] = from;
    list.edge_to[list.edge_count] = to;
    list.edge_count += 1;
}

/// Collect a named type's dependencies. `current` is the named type whose
/// fields are being traversed, so back-edges are recorded as dependency
/// edges and grouped into strongly connected components later.
fn collectTypeDepth(comptime T: type, list: *TypeList, comptime current: type, depth: usize) bool {
    if (depth > MAX_TYPE_SET * 4) return false;
    const info = @typeInfo(T);
    switch (info) {
        .bool, .int, .float => return true,
        .@"struct" => |s| {
            if (T == cdr.Str or T == cdr.WChar or T == cdr.WStr) return true;
            if (comptime cdr.stringBound(T) != null) return true;
            if (comptime sequenceInfo(T)) |sequence_info| {
                return collectTypeDepth(sequence_info.element, list, current, depth + 1);
            }
            if (@hasDecl(T, "xtypes_map")) {
                const map_info = T.xtypes_map;
                if (!collectTypeDepth(map_info.key, list, current, depth + 1)) return false;
                if (!collectTypeDepth(map_info.value, list, current, depth + 1)) return false;
                return true;
            }
            if (@hasDecl(T, "xtypes_union")) {
                if (comptime T != current) recordEdge(list, current, T);
                if (comptime isVisiting(list, T)) return true;
                if (comptime isCollected(list, T)) return true;
                if (list.visiting_count == list.visiting.len) return false;
                list.visiting[list.visiting_count] = T;
                list.visiting_count += 1;
                const ok = blk: {
                    const union_info = T.xtypes_union;
                    if (!collectTypeDepth(union_info.discriminator, list, T, depth + 1)) break :blk false;
                    const Payload = @FieldType(T, "payload");
                    inline for (union_info.cases) |case| {
                        if (!collectTypeDepth(@FieldType(Payload, case.field), list, T, depth + 1)) break :blk false;
                    }
                    break :blk true;
                };
                list.visiting_count -= 1;
                if (!ok) return false;
                if (list.count == list.types.len) return false;
                list.types[list.count] = T;
                list.count += 1;
                return true;
            }
            if (comptime T != current) recordEdge(list, current, T);
            if (comptime isVisiting(list, T)) {
                recordEdge(list, current, T);
                return true;
            }
            if (comptime isCollected(list, T)) {
                recordEdge(list, current, T);
                return true;
            }
            if (list.visiting_count == list.visiting.len) return false;
            list.visiting[list.visiting_count] = T;
            list.visiting_count += 1;
            const ok = blk: {
                if (comptime enumInner(T)) |inner| {
                    // The wrapper is the registered enum type; the inner enum
                    // is not a separate TypeObject.
                    if (@typeInfo(inner) != .@"enum") break :blk false;
                } else if (comptime aliasTarget(T)) |target| {
                    if (!collectTypeDepth(target, list, T, depth + 1)) break :blk false;
                } else if (comptime extensibleInner(T)) |inner| {
                    const inner_info = @typeInfo(inner);
                    if (inner_info != .@"struct") break :blk false;
                    inline for (inner_info.@"struct".fields) |field| {
                        if (field.is_comptime) continue;
                        if (!collectTypeDepth(field.type, list, T, depth + 1)) break :blk false;
                    }
                } else if (comptime mutableInner(T)) |inner| {
                    const inner_info = @typeInfo(inner);
                    if (inner_info != .@"struct") break :blk false;
                    inline for (inner_info.@"struct".fields) |field| {
                        if (field.is_comptime) continue;
                        if (!collectTypeDepth(field.type, list, T, depth + 1)) break :blk false;
                    }
                } else {
                    inline for (s.fields) |field| {
                        if (field.is_comptime) continue;
                        if (!collectTypeDepth(field.type, list, T, depth + 1)) break :blk false;
                    }
                }
                break :blk true;
            };
            list.visiting_count -= 1;
            if (!ok) return false;
            if (list.count == list.types.len) return false;
            list.types[list.count] = T;
            list.count += 1;
            return true;
        },
        .@"enum" => {
            if (comptime T != current) recordEdge(list, current, T);
            if (comptime isVisiting(list, T)) {
                recordEdge(list, current, T);
                return true;
            }
            if (comptime isCollected(list, T)) {
                recordEdge(list, current, T);
                return true;
            }
            if (list.count == list.types.len) return false;
            list.types[list.count] = T;
            list.count += 1;
            return true;
        },
        .@"union" => |u| {
            if (comptime T != current) recordEdge(list, current, T);
            if (comptime isVisiting(list, T)) {
                recordEdge(list, current, T);
                return true;
            }
            if (comptime isCollected(list, T)) {
                recordEdge(list, current, T);
                return true;
            }
            if (list.visiting_count == list.visiting.len) return false;
            list.visiting[list.visiting_count] = T;
            list.visiting_count += 1;
            const ok = blk: {
                const tag_type = u.tag_type orelse break :blk false;
                if (!collectTypeDepth(tag_type, list, T, depth + 1)) break :blk false;
                inline for (u.fields) |field| {
                    if (!collectTypeDepth(field.type, list, T, depth + 1)) break :blk false;
                }
                break :blk true;
            };
            list.visiting_count -= 1;
            if (!ok) return false;
            if (list.count == list.types.len) return false;
            list.types[list.count] = T;
            list.count += 1;
            return true;
        },
        .array => |a| return collectTypeDepth(a.child, list, current, depth + 1),
        .pointer => |p| return p.size == .slice and collectTypeDepth(p.child, list, current, depth + 1),
        .optional => |o| return collectTypeDepth(o.child, list, current, depth + 1),
        else => return false,
    }
}

/// Strongly connected component metadata over the post-order type list.
const SccInfo = struct {
    component: [MAX_TYPE_SET]i16 = .{-1} ** MAX_TYPE_SET,
    length: [MAX_TYPE_SET]i32 = .{0} ** MAX_TYPE_SET,
    index: [MAX_TYPE_SET]i32 = .{0} ** MAX_TYPE_SET,
    recursive: [MAX_TYPE_SET]bool = .{false} ** MAX_TYPE_SET,
    component_count: usize = 0,
    /// Members of each component, sorted by type name.
    members: [MAX_TYPE_SET][MAX_TYPE_SET]u16 = undefined,
    member_count: [MAX_TYPE_SET]u16 = .{0} ** MAX_TYPE_SET,
    /// Dependency depth, used to process components in order.
    depth: [MAX_TYPE_SET]u16 = .{0} ** MAX_TYPE_SET,
};

fn typeNameFor(comptime list: TypeList, comptime root_name: []const u8, index: usize) []const u8 {
    if (index == list.count - 1) return root_name;
    const T = list.types[index];
    if (unionInfo(T)) |info| {
        if (info.name) |name| return name;
    }
    if (enumName(T)) |name| return name;
    if (aliasName(T)) |name| return name;
    if (extensibleName(T)) |name| return name;
    if (mutableName(T)) |name| return name;
    return @typeName(T);
}

fn typeNameLess(comptime list: TypeList, comptime root_name: []const u8, a: usize, b: usize) bool {
    const order = std.mem.order(u8, typeNameFor(list, root_name, a), typeNameFor(list, root_name, b));
    if (order != .eq) return order == .lt;
    return a < b;
}

fn componentDepth(info: *SccInfo, comptime list: TypeList, c: usize, visiting: *[MAX_TYPE_SET]bool) u16 {
    if (info.depth[c] != 0) return info.depth[c];
    if (visiting[c]) return 0;
    visiting[c] = true;
    var max: u16 = 0;
    for (0..list.count) |i| {
        if (info.component[i] != @as(i16, @intCast(c))) continue;
        for (0..list.count) |j| {
            if (!list.edges[i][j]) continue;
            const dependency = info.component[j];
            if (dependency < 0 or dependency == @as(i16, @intCast(c))) continue;
            const depth = componentDepth(info, list, @intCast(dependency), visiting);
            if (depth + 1 > max) max = depth + 1;
        }
    }
    visiting[c] = false;
    info.depth[c] = if (max == 0) 1 else max;
    return info.depth[c];
}

/// Compute the SCCs of the collected type graph and order each component's
/// members by provisional names; buildTypeSet applies the protocol names.
fn computeSccs(comptime list: TypeList, comptime root_name: []const u8) SccInfo {
    @setEvalBranchQuota(2_000_000);
    var info = SccInfo{};
    var reach = list.edges;
    for (0..list.count) |k| {
        for (0..list.count) |i| {
            if (!reach[i][k]) continue;
            for (0..list.count) |j| {
                if (reach[k][j]) reach[i][j] = true;
            }
        }
    }
    for (0..list.count) |i| {
        if (info.component[i] >= 0) continue;
        const c = info.component_count;
        info.component_count += 1;
        for (0..list.count) |j| {
            if (i == j or (reach[i][j] and reach[j][i])) {
                info.component[j] = @intCast(c);
                info.members[c][info.member_count[c]] = @intCast(j);
                info.member_count[c] += 1;
            }
        }
        info.recursive[c] = info.member_count[c] > 1 or list.edges[i][i];
    }
    for (0..info.component_count) |c| {
        var a: usize = 1;
        while (a < info.member_count[c]) : (a += 1) {
            const key = info.members[c][a];
            var b = a;
            while (b > 0 and typeNameLess(list, root_name, key, info.members[c][b - 1])) : (b -= 1) {
                info.members[c][b] = info.members[c][b - 1];
            }
            info.members[c][b] = key;
        }
        if (info.recursive[c]) {
            for (info.members[c][0..info.member_count[c]], 0..) |member, position| {
                info.index[member] = @intCast(position + 1);
                info.length[member] = @intCast(info.member_count[c]);
            }
        }
    }
    var visiting = [_]bool{false} ** MAX_TYPE_SET;
    for (0..info.component_count) |c| {
        visiting = [_]bool{false} ** MAX_TYPE_SET;
        _ = componentDepth(&info, list, c, &visiting);
    }
    return info;
}

fn typeIndex(comptime list: TypeList, comptime T: type) ?usize {
    for (list.types[0..list.count], 0..) |existing, i| {
        if (existing == T) return i;
    }
    return null;
}

/// Generated TypeObjects for a root type and its nested struct dependencies.
pub const TypeSet = struct {
    minimal: [MAX_TYPE_SET]Built = undefined,
    complete: [MAX_TYPE_SET]Built = undefined,
    hashes: [MAX_TYPE_SET][14]u8 = undefined,
    complete_hashes: [MAX_TYPE_SET][14]u8 = undefined,
    /// SCC metadata for each type. `scc_component` is the component id and
    /// `scc_recursive` tells whether the component needs SCC identifiers.
    scc_recursive: [MAX_TYPE_SET]bool = .{false} ** MAX_TYPE_SET,
    scc_component: [MAX_TYPE_SET]i16 = .{-1} ** MAX_TYPE_SET,
    scc_length: [MAX_TYPE_SET]i32 = .{0} ** MAX_TYPE_SET,
    scc_index: [MAX_TYPE_SET]i32 = .{0} ** MAX_TYPE_SET,
    scc_component_hashes: [MAX_TYPE_SET][14]u8 = .{.{0} ** 14} ** MAX_TYPE_SET,
    scc_component_complete_hashes: [MAX_TYPE_SET][14]u8 = .{.{0} ** 14} ** MAX_TYPE_SET,
    /// Component currently being generated, and whether its SCC references
    /// use the zero placeholder hash.
    scc_current_component: i16 = -1,
    scc_placeholder: bool = false,
    count: usize = 0,

    pub fn rootMinimal(self: *const TypeSet) []const u8 {
        return self.minimal[self.count - 1].slice();
    }

    pub fn rootComplete(self: *const TypeSet) []const u8 {
        return self.complete[self.count - 1].slice();
    }

    pub fn rootHash(self: *const TypeSet) [14]u8 {
        return self.hashes[self.count - 1];
    }

    pub fn rootCompleteHash(self: *const TypeSet) [14]u8 {
        return self.complete_hashes[self.count - 1];
    }
};

/// True when `T` can be described by a minimal TypeObject.
pub fn supported(comptime T: type) bool {
    if (!isTypeRoot(T)) return false;
    const list: ?TypeList = comptime blk: {
        var l = TypeList{};
        if (!collectType(T, &l)) break :blk null;
        break :blk l;
    };
    return list != null;
}

fn primitiveKind(comptime T: type) u8 {
    const info = @typeInfo(T);
    return switch (info) {
        .bool => TK_BOOLEAN,
        .int => |i| switch (i.signedness) {
            .unsigned => switch (i.bits) {
                8 => TK_BYTE,
                16 => TK_UINT16,
                32 => TK_UINT32,
                64 => TK_UINT64,
                else => @compileError("unsupported integer width"),
            },
            .signed => switch (i.bits) {
                8 => TK_CHAR8,
                16 => TK_INT16,
                32 => TK_INT32,
                64 => TK_INT64,
                else => @compileError("unsupported integer width"),
            },
        },
        .float => |f| switch (f.bits) {
            32 => TK_FLOAT32,
            64 => TK_FLOAT64,
            128 => TK_FLOAT128,
            else => @compileError("unsupported float width"),
        },
        else => @compileError("not a primitive type"),
    };
}

fn elementIsHash(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => blk: {
            // Plain collections (maps, sequences, arrays, bounded strings)
            // are fully descriptive, not hash-referenced.
            if (@hasDecl(T, "xtypes_map")) break :blk false;
            if (@hasDecl(T, "xtypes_sequence")) break :blk false;
            if (@hasDecl(T, "xtypes_string_bound")) break :blk false;
            break :blk T != cdr.Str and T != cdr.WChar and T != cdr.WStr;
        },
        .@"enum" => true,
        .array => |a| elementIsHash(a.child),
        .pointer => |p| elementIsHash(p.child),
        .optional => |o| elementIsHash(o.child),
        else => false,
    };
}

const ArrayInfo = struct {
    bounds: [8]u32 = undefined,
    count: usize = 0,
    element: type = u8,
};

/// Flatten nested Zig arrays into one XTypes multi-dimensional array
/// descriptor. The wire data layout is already row-major, so only the
/// TypeIdentifier needs flattening.
fn arrayInfo(comptime T: type) ArrayInfo {
    var out = ArrayInfo{};
    var current = T;
    while (@typeInfo(current) == .array) {
        const a = @typeInfo(current).array;
        if (out.count == out.bounds.len) @compileError("too many array dimensions");
        out.bounds[out.count] = @intCast(a.len);
        out.count += 1;
        current = a.child;
    }
    out.element = current;
    return out;
}

fn writeTypeIdentifier(
    b: *Builder,
    comptime T: type,
    comptime list: TypeList,
    set: *const TypeSet,
    comptime complete: bool,
) void {
    const info = @typeInfo(T);
    switch (info) {
        .bool, .int, .float => b.putU8(primitiveKind(T)),
        .@"enum" => {
            const index = comptime typeIndex(list, T).?;
            if (set.scc_recursive[index]) {
                writeSccIdentifier(b, complete, set, index);
            } else {
                b.putU8(if (complete) EK_COMPLETE else EK_MINIMAL);
                b.putBytes(if (complete) &set.complete_hashes[index] else &set.hashes[index]);
            }
        },
        .@"struct" => {
            if (@hasDecl(T, "xtypes_map")) {
                const map_info = T.xtypes_map;
                const equiv: u8 = if (comptime elementIsHash(map_info.key) or elementIsHash(map_info.value))
                    (if (complete) EK_COMPLETE else EK_MINIMAL)
                else
                    EK_BOTH;
                if (map_info.bound <= 255) {
                    b.putU8(TI_PLAIN_MAP_SMALL);
                    b.putU8(equiv);
                    b.putU16(TRY_CONSTRUCT1);
                    b.putU8(@intCast(map_info.bound));
                    writeTypeIdentifier(b, map_info.value, list, set, complete);
                    b.putU16(TRY_CONSTRUCT1); // key_flags
                    writeTypeIdentifier(b, map_info.key, list, set, complete);
                } else {
                    b.putU8(TI_PLAIN_MAP_LARGE);
                    b.putU8(equiv);
                    b.putU16(TRY_CONSTRUCT1);
                    b.putU32(map_info.bound);
                    writeTypeIdentifier(b, map_info.value, list, set, complete);
                    b.putU16(TRY_CONSTRUCT1); // key_flags
                    writeTypeIdentifier(b, map_info.key, list, set, complete);
                }
            } else if (comptime cdr.stringBound(T)) |bound| {
                const wide = comptime cdr.isWideStringWrapper(T);
                const small = bound <= 0xff;
                b.putU8(if (wide)
                    (if (small) TI_STRING16_SMALL else TI_STRING16_LARGE)
                else
                    (if (small) TI_STRING8_SMALL else TI_STRING8_LARGE));
                if (small) {
                    b.putU8(@intCast(bound));
                } else {
                    b.putU32(bound);
                }
            } else if (comptime sequenceInfo(T)) |sequence_info| {
                const small = sequence_info.bound <= 0xff;
                const equiv: u8 = if (comptime elementIsHash(sequence_info.element))
                    (if (complete) EK_COMPLETE else EK_MINIMAL)
                else
                    EK_BOTH;
                b.putU8(if (small) TI_PLAIN_SEQUENCE_SMALL else TI_PLAIN_SEQUENCE_LARGE);
                b.putU8(equiv);
                b.putU16(TRY_CONSTRUCT1);
                if (small) {
                    b.putU8(@intCast(sequence_info.bound));
                } else {
                    b.putU32(sequence_info.bound);
                }
                writeTypeIdentifier(b, sequence_info.element, list, set, complete);
            } else if (@hasDecl(T, "xtypes_union")) {
                const index = comptime typeIndex(list, T).?;
                if (set.scc_recursive[index]) {
                    writeSccIdentifier(b, complete, set, index);
                } else {
                    b.putU8(if (complete) EK_COMPLETE else EK_MINIMAL);
                    b.putBytes(if (complete) &set.complete_hashes[index] else &set.hashes[index]);
                }
            } else if (T == cdr.Str) {
                b.putU8(TI_STRING8_SMALL);
                b.putU8(0); // unbounded string
            } else if (T == cdr.WStr) {
                b.putU8(TI_STRING16_SMALL);
                b.putU8(0); // unbounded wide string
            } else if (T == cdr.WChar) {
                b.putU8(TK_CHAR16);
            } else {
                const index = comptime typeIndex(list, T).?;
                if (set.scc_recursive[index]) {
                    writeSccIdentifier(b, complete, set, index);
                } else {
                    b.putU8(if (complete) EK_COMPLETE else EK_MINIMAL);
                    b.putBytes(if (complete) &set.complete_hashes[index] else &set.hashes[index]);
                }
            }
        },
        .@"union" => {
            const index = comptime typeIndex(list, T).?;
            if (set.scc_recursive[index]) {
                writeSccIdentifier(b, complete, set, index);
            } else {
                b.putU8(if (complete) EK_COMPLETE else EK_MINIMAL);
                b.putBytes(if (complete) &set.complete_hashes[index] else &set.hashes[index]);
            }
        },
        .array => {
            const array_info = comptime arrayInfo(T);
            const equiv: u8 = if (comptime elementIsHash(array_info.element))
                (if (complete) EK_COMPLETE else EK_MINIMAL)
            else
                EK_BOTH;
            const small = comptime blk: {
                var fits = true;
                for (0..array_info.count) |i| {
                    if (array_info.bounds[i] > 255) fits = false;
                }
                break :blk fits;
            };
            b.putU8(if (small) TI_PLAIN_ARRAY_SMALL else TI_PLAIN_ARRAY_LARGE);
            b.putU8(equiv);
            b.putU16(TRY_CONSTRUCT1);
            b.putU32(@intCast(array_info.count));
            inline for (0..array_info.count) |i| {
                if (comptime small) {
                    b.putU8(@intCast(array_info.bounds[i]));
                } else {
                    b.putU32(array_info.bounds[i]);
                }
            }
            writeTypeIdentifier(b, array_info.element, list, set, complete);
        },
        .pointer => |p| {
            b.putU8(TI_PLAIN_SEQUENCE_SMALL);
            b.putU8(if (comptime elementIsHash(p.child))
                (if (complete) EK_COMPLETE else EK_MINIMAL)
            else
                EK_BOTH);
            b.putU16(TRY_CONSTRUCT1);
            b.putU8(0); // unbounded
            writeTypeIdentifier(b, p.child, list, set, complete);
        },
        .optional => |o| writeTypeIdentifier(b, o.child, list, set, complete),
        else => @compileError("unsupported member type: " ++ @typeName(T)),
    }
}

fn keyLayout(comptime T: type) type {
    if (@typeInfo(T) != .@"struct") return T;
    if (@hasDecl(T, "xtypes_alias_target")) return keyLayout(T.xtypes_alias_target);
    if (@hasDecl(T, "xtypes_extensible_inner")) return keyLayout(T.xtypes_extensible_inner);
    if (@hasDecl(T, "xtypes_mutable_inner")) return keyLayout(T.xtypes_mutable_inner);
    return T;
}

/// Key fields declared by a nested keyed struct.
fn typeKeyFields(comptime T: type) []const []const u8 {
    const Layout = keyLayout(T);
    if (@typeInfo(Layout) != .@"struct") return &.{};
    if (@hasDecl(Layout, "xtypes_key_fields")) return Layout.xtypes_key_fields;
    return &.{};
}

fn isNonSerialized(comptime T: type, comptime name: []const u8) bool {
    const Layout = keyLayout(T);
    if (@typeInfo(Layout) != .@"struct") return false;
    if (!@hasDecl(Layout, "xtypes_non_serialized")) return false;
    inline for (Layout.xtypes_non_serialized) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn isMustUnderstand(comptime T: type, comptime name: []const u8) bool {
    const Layout = keyLayout(T);
    if (@typeInfo(Layout) != .@"struct") return false;
    if (!@hasDecl(Layout, "xtypes_must_understand")) return false;
    inline for (Layout.xtypes_must_understand) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn memberId(comptime T: type, comptime index: usize) u32 {
    return member_ids.get(T, index, @typeInfo(T).@"struct".fields[index].name);
}

fn writeMemberAnnotations(b: *Builder, comptime T: type, comptime name: []const u8) void {
    const hash_id = comptime member_ids.annotation(T, name);
    b.putU8(if (hash_id != null) 1 else 0);
    if (hash_id) |value| {
        b.padTo(4);
        const header = b.reserveU32();
        const start = b.out.len;
        b.putU8(0); // unit absent
        b.putU8(0); // min absent
        b.putU8(0); // max absent
        b.putU8(1); // hash_id present
        b.putU32(@intCast(value.len + 1));
        b.putBytes(value);
        b.putU8(0);
        b.patchU32(header, @intCast(b.out.len - start));
    }
    b.putU8(0); // ann_custom absent
}

fn generateMinimalObject(
    comptime T: type,
    comptime key_fields: []const []const u8,
    comptime list: TypeList,
    set: *const TypeSet,
) ?Built {
    @setEvalBranchQuota(100_000);
    if (comptime !isNestedStruct(T)) return null;
    const layout = comptime blk: {
        if (extensibleInner(T)) |inner| break :blk inner;
        if (mutableInner(T)) |inner| break :blk inner;
        break :blk T;
    };
    const info = @typeInfo(layout);
    if (info != .@"struct") return null;
    const flags: u16 = blk: {
        var value: u16 = if (comptime extensibleInner(T) != null)
            IS_APPENDABLE
        else if (comptime mutableInner(T) != null)
            IS_MUTABLE
        else
            IS_FINAL;
        if (comptime usesHashAutoid(T)) value |= IS_AUTOID_HASH;
        break :blk value;
    };

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_STRUCTURE);
    b.putU16(flags);
    // MinimalStructHeader (APPENDABLE): base type and an empty detail.
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(TK_NONE);
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // member_seq (sequence of APPENDABLE MinimalStructMember).
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    const serialized_member_count = comptime blk: {
        var count: usize = 0;
        for (info.@"struct".fields) |field| {
            if (field.is_comptime) continue;
            if (isNonSerialized(layout, field.name)) continue;
            count += 1;
        }
        break :blk count;
    };
    b.putU32(@intCast(serialized_member_count));
    inline for (info.@"struct".fields, 0..) |field, index| {
        if (field.is_comptime) continue;
        if (comptime isNonSerialized(layout, field.name)) continue;
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(memberId(layout, index));
        var member_flags: u16 = TRY_CONSTRUCT1;
        if (@typeInfo(field.type) == .optional) member_flags |= IS_OPTIONAL;
        if (comptime isKeyField(key_fields, field.name)) member_flags |= IS_KEY | IS_MUST_UNDERSTAND;
        if (comptime isMustUnderstand(layout, field.name)) member_flags |= IS_MUST_UNDERSTAND;
        b.putU16(member_flags);
        writeTypeIdentifier(&b, field.type, list, set, false);
        b.putBytes(&nameHash(field.name));
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateCompleteObject(
    comptime T: type,
    comptime key_fields: []const []const u8,
    type_name: []const u8,
    comptime list: TypeList,
    set: *const TypeSet,
) ?Built {
    if (comptime !isNestedStruct(T)) return null;
    const layout = comptime blk: {
        if (extensibleInner(T)) |inner| break :blk inner;
        if (mutableInner(T)) |inner| break :blk inner;
        break :blk T;
    };
    const info = @typeInfo(layout);
    if (info != .@"struct") return null;
    const flags: u16 = blk: {
        var value: u16 = if (comptime extensibleInner(T) != null)
            IS_APPENDABLE
        else if (comptime mutableInner(T) != null)
            IS_MUTABLE
        else
            IS_FINAL;
        if (comptime usesHashAutoid(T)) value |= IS_AUTOID_HASH;
        break :blk value;
    };

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_STRUCTURE);
    b.putU16(flags);
    // CompleteStructHeader (APPENDABLE).
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(TK_NONE);
    // CompleteTypeDetail (FINAL): optional annotations, then the type name.
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(type_name.len + 1));
    b.putBytes(type_name);
    b.putU8(0); // string terminator
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // member_seq (sequence of APPENDABLE CompleteStructMember).
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    const serialized_member_count = comptime blk: {
        var count: usize = 0;
        for (info.@"struct".fields) |field| {
            if (field.is_comptime) continue;
            if (isNonSerialized(layout, field.name)) continue;
            count += 1;
        }
        break :blk count;
    };
    b.putU32(@intCast(serialized_member_count));
    inline for (info.@"struct".fields, 0..) |field, index| {
        if (field.is_comptime) continue;
        if (comptime isNonSerialized(layout, field.name)) continue;
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(memberId(layout, index));
        var member_flags: u16 = TRY_CONSTRUCT1;
        if (@typeInfo(field.type) == .optional) member_flags |= IS_OPTIONAL;
        if (comptime isKeyField(key_fields, field.name)) member_flags |= IS_KEY | IS_MUST_UNDERSTAND;
        if (comptime isMustUnderstand(layout, field.name)) member_flags |= IS_MUST_UNDERSTAND;
        b.putU16(member_flags);
        writeTypeIdentifier(&b, field.type, list, set, true);
        b.putU32(@intCast(field.name.len + 1));
        b.putBytes(field.name);
        b.putU8(0); // string terminator
        writeMemberAnnotations(&b, layout, field.name);
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

const EnumFields = struct {
    fields: [64]std.builtin.Type.EnumField = undefined,
    count: usize = 0,
};

fn sortedEnumFields(comptime T: type) EnumFields {
    var out = EnumFields{};
    for (@typeInfo(T).@"enum".fields) |field| {
        var i = out.count;
        while (i > 0 and out.fields[i - 1].value > field.value) : (i -= 1) {
            out.fields[i] = out.fields[i - 1];
        }
        out.fields[i] = field;
        out.count += 1;
    }
    return out;
}

fn enumBitBound(comptime T: type) u16 {
    const tag = @typeInfo(T).@"enum".tag_type;
    return switch (@typeInfo(tag)) {
        .int => |i| @intCast(i.bits),
        else => 32,
    };
}

/// Wrap an enum as an IDL `@appendable` type. The wrapper encodes exactly like
/// the enum, but its TypeObject carries IS_APPENDABLE so literals can evolve
/// under XTypes assignability.
pub fn AppendableEnum(comptime E: type, comptime name: []const u8) type {
    if (@typeInfo(E) != .@"enum") @compileError("AppendableEnum requires an enum type");
    return struct {
        pub const xtypes_enum_inner = E;
        pub const xtypes_enum_name = name;
        value: E,
    };
}

/// Build an enum value from its numeric literal, for both plain enums and
/// `AppendableEnum` wrappers. The IDL compiler uses it to render `@default`
/// values without having to know which mapping the enum uses.
pub fn enumValue(comptime T: type, comptime value: anytype) T {
    if (@typeInfo(T) == .@"enum") return @enumFromInt(value);
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "xtypes_enum_inner")) {
        return .{ .value = @enumFromInt(value) };
    }
    @compileError("enumValue requires an enum type");
}

fn enumInner(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_enum_inner")) return null;
    return T.xtypes_enum_inner;
}

fn enumName(comptime T: type) ?[]const u8 {
    if (@typeInfo(T) != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_enum_name")) return null;
    return T.xtypes_enum_name;
}

fn enumType(comptime T: type) type {
    return enumInner(T) orelse T;
}

fn enumFlags(comptime T: type) u16 {
    return if (enumInner(T) != null) IS_APPENDABLE else IS_FINAL;
}

fn isDefaultLiteral(comptime E: type, comptime name: []const u8) bool {
    if (!@hasDecl(E, "xtypes_default_literal")) return false;
    return std.mem.eql(u8, E.xtypes_default_literal, name);
}

fn generateMinimalEnum(comptime T: type) ?Built {
    @setEvalBranchQuota(100_000);
    const E = comptime enumType(T);
    if (@typeInfo(E) != .@"enum") return null;
    const sorted = comptime sortedEnumFields(E);
    const bit_bound = comptime enumBitBound(E);

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_ENUM);
    b.putU16(comptime enumFlags(T));
    // MinimalEnumeratedHeader (APPENDABLE): bit bound.
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU16(bit_bound);
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // literal_seq (sequence of APPENDABLE MinimalEnumeratedLiteral).
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(sorted.count);
    inline for (0..sorted.count) |field_index| {
        const field = sorted.fields[field_index];
        b.padTo(4);
        const literal_dheader = b.reserveU32();
        const literal_start = b.out.len;
        // CommonEnumeratedLiteral (APPENDABLE): value and flags.
        const common_dheader = b.reserveU32();
        const common_start = b.out.len;
        b.putI32(field.value);
        b.putU16(if (comptime isDefaultLiteral(E, field.name)) IS_DEFAULT else 0);
        b.patchU32(common_dheader, @intCast(b.out.len - common_start));
        b.putBytes(&nameHash(field.name));
        b.patchU32(literal_dheader, @intCast(b.out.len - literal_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateCompleteEnum(comptime T: type, type_name: []const u8) ?Built {
    const E = comptime enumType(T);
    if (@typeInfo(E) != .@"enum") return null;
    const sorted = comptime sortedEnumFields(E);
    const bit_bound = comptime enumBitBound(E);

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_ENUM);
    b.putU16(comptime enumFlags(T));
    // CompleteEnumeratedHeader (APPENDABLE).
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU16(bit_bound);
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(type_name.len + 1));
    b.putBytes(type_name);
    b.putU8(0); // string terminator
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // literal_seq (sequence of APPENDABLE CompleteEnumeratedLiteral).
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(sorted.count);
    inline for (0..sorted.count) |field_index| {
        const field = sorted.fields[field_index];
        b.padTo(4);
        const literal_dheader = b.reserveU32();
        const literal_start = b.out.len;
        const common_dheader = b.reserveU32();
        const common_start = b.out.len;
        b.putI32(field.value);
        b.putU16(if (comptime isDefaultLiteral(E, field.name)) IS_DEFAULT else 0);
        b.patchU32(common_dheader, @intCast(b.out.len - common_start));
        // CompleteMemberDetail (FINAL): name and optional annotations.
        b.putU32(@intCast(field.name.len + 1));
        b.putBytes(field.name);
        b.putU8(0); // string terminator
        b.putU8(0); // ann_builtin absent
        b.putU8(0); // ann_custom absent
        b.patchU32(literal_dheader, @intCast(b.out.len - literal_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateMinimalBitmask(comptime T: type) ?Built {
    const info = comptime bitmaskInfo(T) orelse return null;
    const s = @typeInfo(T).@"struct";

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_BITMASK);
    // MinimalBitmaskType is APPENDABLE.
    b.padTo(4);
    const type_dheader = b.reserveU32();
    const type_start = b.out.len;
    b.putU16(IS_FINAL); // bitmask_flags (idlc sets IS_FINAL)
    // MinimalBitmaskHeader = MinimalEnumeratedHeader (APPENDABLE).
    b.padTo(4);
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU16(info.bits);
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // flag_seq (APPENDABLE sequence of APPENDABLE MinimalBitflag).
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(info.count);
    inline for (s.fields) |field| {
        if (field.is_comptime or field.type != bool) continue;
        b.padTo(4);
        const flag_dheader = b.reserveU32();
        const flag_start = b.out.len;
        // CommonBitflag (FINAL): position and flags.
        b.putU16(@intCast(@bitOffsetOf(T, field.name)));
        b.putU16(0);
        b.putBytes(&nameHash(field.name));
        b.patchU32(flag_dheader, @intCast(b.out.len - flag_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(type_dheader, @intCast(b.out.len - type_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateCompleteBitmask(comptime T: type, type_name: []const u8) ?Built {
    const info = comptime bitmaskInfo(T) orelse return null;
    const s = @typeInfo(T).@"struct";

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_BITMASK);
    // CompleteBitmaskType is APPENDABLE.
    b.padTo(4);
    const type_dheader = b.reserveU32();
    const type_start = b.out.len;
    b.putU16(IS_FINAL); // bitmask_flags (idlc sets IS_FINAL)
    // CompleteBitmaskHeader = CompleteEnumeratedHeader (APPENDABLE).
    b.padTo(4);
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU16(info.bits);
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(type_name.len + 1));
    b.putBytes(type_name);
    b.putU8(0); // string terminator
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // flag_seq (APPENDABLE sequence of APPENDABLE CompleteBitflag).
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(info.count);
    inline for (s.fields) |field| {
        if (field.is_comptime or field.type != bool) continue;
        b.padTo(4);
        const flag_dheader = b.reserveU32();
        const flag_start = b.out.len;
        b.putU16(@intCast(@bitOffsetOf(T, field.name)));
        b.putU16(0);
        // CompleteMemberDetail (FINAL): name and optional annotations.
        b.putU32(@intCast(field.name.len + 1));
        b.putBytes(field.name);
        b.putU8(0); // string terminator
        b.putU8(0); // ann_builtin absent
        b.putU8(0); // ann_custom absent
        b.patchU32(flag_dheader, @intCast(b.out.len - flag_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(type_dheader, @intCast(b.out.len - type_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateMinimalAlias(
    comptime T: type,
    comptime list: TypeList,
    set: *const TypeSet,
) ?Built {
    const target = comptime aliasTarget(T) orelse return null;
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_ALIAS);
    b.putU16(0); // alias_flags
    // MinimalAliasHeader (APPENDABLE): empty.
    const header_dheader = b.reserveU32();
    b.patchU32(header_dheader, 0);
    // MinimalAliasBody (APPENDABLE) with CommonAliasBody (FINAL).
    const body_dheader = b.reserveU32();
    const body_start = b.out.len;
    b.putU16(0); // related_flags
    writeTypeIdentifier(&b, target, list, set, false);
    b.patchU32(body_dheader, @intCast(b.out.len - body_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateCompleteAlias(
    comptime T: type,
    type_name: []const u8,
    comptime list: TypeList,
    set: *const TypeSet,
) ?Built {
    const target = comptime aliasTarget(T) orelse return null;
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_ALIAS);
    b.putU16(0); // alias_flags
    // CompleteAliasHeader (APPENDABLE) with CompleteTypeDetail (FINAL).
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(type_name.len + 1));
    b.putBytes(type_name);
    b.putU8(0); // string terminator
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // CompleteAliasBody (APPENDABLE).
    const body_dheader = b.reserveU32();
    const body_start = b.out.len;
    b.putU16(0); // related_flags
    writeTypeIdentifier(&b, target, list, set, true);
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.patchU32(body_dheader, @intCast(b.out.len - body_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateMinimalBitset(comptime T: type) ?Built {
    const info = comptime bitsetInfo(T) orelse return null;

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_BITSET);
    // MinimalBitsetType is APPENDABLE.
    b.padTo(4);
    const type_dheader = b.reserveU32();
    const type_start = b.out.len;
    b.putU16(0); // bitset_flags (unused)
    // MinimalBitsetHeader is APPENDABLE and empty.
    b.padTo(4);
    b.putU32(0);
    // field_seq (APPENDABLE sequence of APPENDABLE MinimalBitfield).
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(info.count));
    inline for (0..info.count) |index| {
        const field = info.fields[index];
        b.padTo(4);
        const field_dheader = b.reserveU32();
        const field_start = b.out.len;
        // CommonBitfield (FINAL): position, flags, bitcount, holder type.
        b.putU16(field.position);
        b.putU16(0);
        b.putU8(field.bits);
        b.putU8(field.holder);
        b.putBytes(&nameHash(field.name));
        b.patchU32(field_dheader, @intCast(b.out.len - field_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(type_dheader, @intCast(b.out.len - type_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateCompleteBitset(comptime T: type, type_name: []const u8) ?Built {
    const info = comptime bitsetInfo(T) orelse return null;

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_BITSET);
    // CompleteBitsetType is APPENDABLE.
    b.padTo(4);
    const type_dheader = b.reserveU32();
    const type_start = b.out.len;
    b.putU16(0); // bitset_flags (unused)
    // CompleteBitsetHeader (APPENDABLE) -> CompleteTypeDetail (FINAL).
    b.padTo(4);
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(type_name.len + 1));
    b.putBytes(type_name);
    b.putU8(0); // string terminator
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // field_seq (APPENDABLE sequence of APPENDABLE CompleteBitfield).
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(info.count));
    inline for (0..info.count) |index| {
        const field = info.fields[index];
        b.padTo(4);
        const field_dheader = b.reserveU32();
        const field_start = b.out.len;
        // CommonBitfield (FINAL): position, flags, bitcount, holder type.
        b.putU16(field.position);
        b.putU16(0);
        b.putU8(field.bits);
        b.putU8(field.holder);
        // CompleteMemberDetail (FINAL): name and optional annotations.
        b.putU32(@intCast(field.name.len + 1));
        b.putBytes(field.name);
        b.putU8(0); // string terminator
        b.putU8(0); // ann_builtin absent
        b.putU8(0); // ann_custom absent
        b.patchU32(field_dheader, @intCast(b.out.len - field_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(type_dheader, @intCast(b.out.len - type_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn unionExtensibilityFlags(comptime extensibility: UnionExtensibility) u16 {
    return switch (extensibility) {
        .final => IS_FINAL,
        .appendable => IS_APPENDABLE,
        .mutable => IS_MUTABLE,
    };
}

fn generateMinimalCustomUnion(
    comptime T: type,
    comptime union_info: UnionInfo,
    comptime list: TypeList,
    set: *const TypeSet,
) ?Built {
    @setEvalBranchQuota(100_000);
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_UNION);
    b.putU16(comptime unionExtensibilityFlags(union_info.extensibility) | (if (usesHashAutoid(T)) IS_AUTOID_HASH else @as(u16, 0)));
    const header_dheader = b.reserveU32();
    b.patchU32(header_dheader, 0);
    const disc_dheader = b.reserveU32();
    const disc_start = b.out.len;
    b.putU16(TRY_CONSTRUCT1 | IS_MUST_UNDERSTAND);
    writeTypeIdentifier(&b, union_info.discriminator, list, set, false);
    b.patchU32(disc_dheader, @intCast(b.out.len - disc_start));
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(union_info.cases.len));
    const Payload = @FieldType(T, "payload");
    inline for (union_info.cases, 0..) |case, index| {
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(member_ids.get(T, index, case.field));
        b.putU16(TRY_CONSTRUCT1 | (if (case.is_default) IS_DEFAULT else 0));
        writeTypeIdentifier(&b, @FieldType(Payload, case.field), list, set, false);
        b.padTo(4);
        b.putU32(@intCast(case.labels.len));
        inline for (case.labels) |label| b.putI32(@intCast(label));
        b.putBytes(&nameHash(case.field));
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateCompleteCustomUnion(
    comptime T: type,
    comptime union_info: UnionInfo,
    type_name: []const u8,
    comptime list: TypeList,
    set: *const TypeSet,
) ?Built {
    @setEvalBranchQuota(100_000);
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_UNION);
    b.putU16(comptime unionExtensibilityFlags(union_info.extensibility) | (if (usesHashAutoid(T)) IS_AUTOID_HASH else @as(u16, 0)));
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(type_name.len + 1));
    b.putBytes(type_name);
    b.putU8(0); // string terminator
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    const disc_dheader = b.reserveU32();
    const disc_start = b.out.len;
    b.putU16(TRY_CONSTRUCT1 | IS_MUST_UNDERSTAND);
    writeTypeIdentifier(&b, union_info.discriminator, list, set, true);
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.patchU32(disc_dheader, @intCast(b.out.len - disc_start));
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(union_info.cases.len));
    const Payload = @FieldType(T, "payload");
    inline for (union_info.cases, 0..) |case, index| {
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(member_ids.get(T, index, case.field));
        b.putU16(TRY_CONSTRUCT1 | (if (case.is_default) IS_DEFAULT else 0));
        writeTypeIdentifier(&b, @FieldType(Payload, case.field), list, set, true);
        b.padTo(4);
        b.putU32(@intCast(case.labels.len));
        inline for (case.labels) |label| b.putI32(@intCast(label));
        b.putU32(@intCast(case.field.len + 1));
        b.putBytes(case.field);
        b.putU8(0); // string terminator
        writeMemberAnnotations(&b, T, case.field);
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateMinimalUnion(
    comptime T: type,
    comptime list: TypeList,
    set: *const TypeSet,
) ?Built {
    @setEvalBranchQuota(100_000);
    if (comptime unionInfo(T)) |union_info| {
        return generateMinimalCustomUnion(T, union_info, list, set);
    }
    const info = @typeInfo(T);
    if (info != .@"union") return null;
    const u = info.@"union";
    const tag_type = u.tag_type orelse return null;

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_UNION);
    b.putU16(IS_FINAL | (if (comptime member_ids.usesHash(T)) IS_AUTOID_HASH else @as(u16, 0)));
    // MinimalUnionHeader (APPENDABLE): empty MinimalTypeDetail.
    const header_dheader = b.reserveU32();
    b.patchU32(header_dheader, 0);
    // MinimalDiscriminatorMember (APPENDABLE).
    const disc_dheader = b.reserveU32();
    const disc_start = b.out.len;
    b.putU16(TRY_CONSTRUCT1 | IS_MUST_UNDERSTAND);
    writeTypeIdentifier(&b, tag_type, list, set, false);
    b.patchU32(disc_dheader, @intCast(b.out.len - disc_start));
    // member_seq (APPENDABLE sequence of APPENDABLE MinimalUnionMember).
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(u.fields.len);
    inline for (u.fields, 0..) |field, index| {
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        // CommonUnionMember (FINAL): id, flags, type, case labels.
        b.putU32(member_ids.get(T, index, field.name));
        b.putU16(TRY_CONSTRUCT1);
        writeTypeIdentifier(&b, field.type, list, set, false);
        b.padTo(4);
        b.putU32(1);
        b.putI32(@intCast(@intFromEnum(@field(tag_type, field.name))));
        b.putBytes(&nameHash(field.name));
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn generateCompleteUnion(
    comptime T: type,
    type_name: []const u8,
    comptime list: TypeList,
    set: *const TypeSet,
) ?Built {
    if (comptime unionInfo(T)) |union_info| {
        return generateCompleteCustomUnion(T, union_info, type_name, list, set);
    }
    const info = @typeInfo(T);
    if (info != .@"union") return null;
    const u = info.@"union";
    const tag_type = u.tag_type orelse return null;

    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_UNION);
    b.putU16(IS_FINAL | (if (comptime member_ids.usesHash(T)) IS_AUTOID_HASH else @as(u16, 0)));
    // CompleteUnionHeader (APPENDABLE) with CompleteTypeDetail (FINAL).
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(type_name.len + 1));
    b.putBytes(type_name);
    b.putU8(0); // string terminator
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // CompleteDiscriminatorMember (APPENDABLE).
    const disc_dheader = b.reserveU32();
    const disc_start = b.out.len;
    b.putU16(TRY_CONSTRUCT1 | IS_MUST_UNDERSTAND);
    writeTypeIdentifier(&b, tag_type, list, set, true);
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.patchU32(disc_dheader, @intCast(b.out.len - disc_start));
    // member_seq (APPENDABLE sequence of APPENDABLE CompleteUnionMember).
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(u.fields.len);
    inline for (u.fields, 0..) |field, index| {
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(member_ids.get(T, index, field.name));
        b.putU16(TRY_CONSTRUCT1);
        writeTypeIdentifier(&b, field.type, list, set, true);
        b.padTo(4);
        b.putU32(1);
        b.putI32(@intCast(@intFromEnum(@field(tag_type, field.name))));
        // CompleteMemberDetail (FINAL): name and optional annotations.
        b.putU32(@intCast(field.name.len + 1));
        b.putBytes(field.name);
        b.putU8(0); // string terminator
        writeMemberAnnotations(&b, T, field.name);
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

/// Build all TypeObjects for `T` and its nested struct dependencies.
fn nestedTypeName(comptime LT: type, type_name: []const u8, comptime is_root: bool) []const u8 {
    if (comptime is_root) return type_name;
    if (@hasDecl(LT, "xtypes_type_name")) return LT.xtypes_type_name;
    if (comptime unionInfo(LT)) |info| {
        if (info.name) |name| return name;
    }
    if (enumName(LT)) |name| return name;
    if (aliasName(LT)) |name| return name;
    if (extensibleName(LT)) |name| return name;
    if (mutableName(LT)) |name| return name;
    return @typeName(LT);
}

fn generateMinimalFor(
    comptime LT: type,
    comptime key_list: []const []const u8,
    comptime types: TypeList,
    set: *TypeSet,
) ?Built {
    return switch (@typeInfo(LT)) {
        .@"enum" => generateMinimalEnum(LT),
        .@"union" => generateMinimalUnion(LT, types, set),
        .@"struct" => if (comptime unionInfo(LT) != null)
            generateMinimalUnion(LT, types, set)
        else if (comptime enumInner(LT) != null)
            generateMinimalEnum(LT)
        else if (comptime aliasTarget(LT) != null)
            generateMinimalAlias(LT, types, set)
        else if (comptime bitsetInfo(LT) != null)
            generateMinimalBitset(LT)
        else if (comptime bitmaskInfo(LT) != null)
            generateMinimalBitmask(LT)
        else
            generateMinimalObject(LT, key_list, types, set),
        else => null,
    };
}

fn generateCompleteFor(
    comptime LT: type,
    comptime key_list: []const []const u8,
    nested_name: []const u8,
    comptime types: TypeList,
    set: *TypeSet,
) ?Built {
    return switch (@typeInfo(LT)) {
        .@"enum" => generateCompleteEnum(LT, nested_name),
        .@"union" => generateCompleteUnion(LT, nested_name, types, set),
        .@"struct" => if (comptime unionInfo(LT) != null)
            generateCompleteUnion(LT, nested_name, types, set)
        else if (comptime enumInner(LT) != null)
            generateCompleteEnum(LT, nested_name)
        else if (comptime aliasTarget(LT) != null)
            generateCompleteAlias(LT, nested_name, types, set)
        else if (comptime bitsetInfo(LT) != null)
            generateCompleteBitset(LT, nested_name)
        else if (comptime bitmaskInfo(LT) != null)
            generateCompleteBitmask(LT, nested_name)
        else
            generateCompleteObject(LT, key_list, nested_name, types, set),
        else => null,
    };
}

fn orderSccMembers(comptime list: TypeList, root_name: []const u8, scc: *SccInfo) void {
    var names: [MAX_TYPE_SET][]const u8 = undefined;
    inline for (0..list.count) |i| names[i] = nestedTypeName(list.types[i], root_name, i == list.count - 1);
    for (0..scc.component_count) |component| {
        const members = scc.members[component][0..scc.member_count[component]];
        var i: usize = 1;
        while (i < members.len) : (i += 1) {
            const member = members[i];
            var j = i;
            while (j > 0 and std.mem.order(u8, names[member], names[members[j - 1]]) == .lt) : (j -= 1) members[j] = members[j - 1];
            members[j] = member;
        }
        if (scc.recursive[component]) for (members, 0..) |member, index| {
            scc.index[member] = @intCast(index + 1);
        };
    }
}

pub fn buildTypeSet(
    comptime T: type,
    comptime key_fields: []const []const u8,
    type_name: []const u8,
) ?TypeSet {
    @setEvalBranchQuota(4_000_000);
    if (comptime !isTypeRoot(T)) return null;
    // Union members cannot be keys in IDL.
    if (comptime isUnionType(T) and key_fields.len != 0) return null;
    const list_opt: ?TypeList = comptime blk: {
        var l = TypeList{};
        if (!collectType(T, &l)) break :blk null;
        break :blk l;
    };
    const types = list_opt orelse return null;
    var scc = comptime computeSccs(types, @typeName(T));
    orderSccMembers(types, type_name, &scc);

    var set = TypeSet{ .count = types.count };
    set.scc_component = scc.component;
    set.scc_length = scc.length;
    set.scc_index = scc.index;
    inline for (0..types.count) |i| {
        set.scc_recursive[i] = scc.recursive[@intCast(scc.component[i])];
    }

    // Process components in dependency order so referenced component hashes
    // are final before a parent TypeObject is generated.
    var order: [MAX_TYPE_SET]u16 = undefined;
    for (0..scc.component_count) |c| order[c] = @intCast(c);
    var a: usize = 1;
    while (a < scc.component_count) : (a += 1) {
        const key = order[a];
        var b = a;
        while (b > 0 and scc.depth[order[b - 1]] > scc.depth[key]) : (b -= 1) {
            order[b] = order[b - 1];
        }
        order[b] = key;
    }

    for (order[0..scc.component_count]) |component_id| {
        const c: usize = component_id;
        const member_count: usize = scc.member_count[c];
        set.scc_current_component = @intCast(c);
        if (scc.recursive[c]) {
            // SCC identifiers hash the ordered member TypeObjects with a
            // placeholder component hash, then the placeholders are replaced
            // with the computed hash (DDS-XTypes 1.3 §7.3.4.9.2).
            set.scc_placeholder = true;
            inline for (0..types.count) |i| {
                if (scc.component[i] == @as(i16, @intCast(c))) {
                    const LT = types.types[i];
                    const is_root = i == types.count - 1;
                    const key_list: []const []const u8 = if (comptime is_root) key_fields else comptime typeKeyFields(LT);
                    const nested_name = nestedTypeName(LT, type_name, is_root);
                    set.minimal[i] = generateMinimalFor(LT, key_list, types, &set) orelse return null;
                    set.complete[i] = generateCompleteFor(LT, key_list, nested_name, types, &set) orelse return null;
                }
            }
            var minimal_objects: [MAX_TYPE_SET][]const u8 = undefined;
            var complete_objects: [MAX_TYPE_SET][]const u8 = undefined;
            for (scc.members[c][0..member_count], 0..) |member_id, position| {
                minimal_objects[position] = set.minimal[member_id].slice();
                complete_objects[position] = set.complete[member_id].slice();
            }
            set.scc_component_hashes[c] = sccHashObjects(minimal_objects[0..member_count]);
            set.scc_component_complete_hashes[c] = sccHashObjects(complete_objects[0..member_count]);
            set.scc_placeholder = false;
            inline for (0..types.count) |i| {
                if (scc.component[i] == @as(i16, @intCast(c))) {
                    const LT = types.types[i];
                    const is_root = i == types.count - 1;
                    const key_list: []const []const u8 = if (comptime is_root) key_fields else comptime typeKeyFields(LT);
                    const nested_name = nestedTypeName(LT, type_name, is_root);
                    set.minimal[i] = generateMinimalFor(LT, key_list, types, &set) orelse return null;
                    set.complete[i] = generateCompleteFor(LT, key_list, nested_name, types, &set) orelse return null;
                    set.hashes[i] = set.scc_component_hashes[c];
                    set.complete_hashes[i] = set.scc_component_complete_hashes[c];
                }
            }
        } else {
            inline for (0..types.count) |i| {
                if (scc.component[i] == @as(i16, @intCast(c))) {
                    const LT = types.types[i];
                    const is_root = i == types.count - 1;
                    const key_list: []const []const u8 = if (comptime is_root) key_fields else comptime typeKeyFields(LT);
                    const nested_name = nestedTypeName(LT, type_name, is_root);
                    set.scc_current_component = -1;
                    set.scc_placeholder = false;
                    const minimal = generateMinimalFor(LT, key_list, types, &set) orelse return null;
                    const complete = generateCompleteFor(LT, key_list, nested_name, types, &set) orelse return null;
                    set.minimal[i] = minimal;
                    set.complete[i] = complete;
                    set.hashes[i] = typeHash(minimal.slice());
                    set.complete_hashes[i] = typeHash(complete.slice());
                }
            }
        }
    }
    return set;
}

/// Build the XCDR2-serialized minimal TypeObject for a flat `T` (no nested
/// struct members).
pub fn minimalTypeObject(comptime T: type, comptime key_fields: []const []const u8) ?Built {
    @setEvalBranchQuota(4_000_000);
    if (comptime isUnionType(T) and key_fields.len != 0) return null;
    const list_opt: ?TypeList = comptime blk: {
        var l = TypeList{};
        if (!collectType(T, &l)) break :blk null;
        break :blk l;
    };
    const types = list_opt orelse return null;
    if (types.count != 1) return null;
    const scc = comptime computeSccs(types, @typeName(T));
    var set = TypeSet{ .count = 1 };
    set.scc_recursive = scc.recursive;
    set.scc_component = scc.component;
    set.scc_length = scc.length;
    set.scc_index = scc.index;
    set.scc_current_component = 0;
    if (scc.recursive[0]) {
        set.scc_placeholder = true;
        const placeholder = generateMinimalFor(T, key_fields, types, &set) orelse return null;
        set.scc_component_hashes[0] = sccHashObjects(&[_][]const u8{placeholder.slice()});
        set.scc_placeholder = false;
        const object = generateMinimalFor(T, key_fields, types, &set) orelse return null;
        set.minimal[0] = object;
        set.hashes[0] = set.scc_component_hashes[0];
        return object;
    }
    const object = generateMinimalFor(T, key_fields, types, &set) orelse return null;
    set.minimal[0] = object;
    set.hashes[0] = typeHash(object.slice());
    return object;
}

/// Build the XCDR2-serialized complete TypeObject for a flat `T`.
pub fn completeTypeObject(
    comptime T: type,
    comptime key_fields: []const []const u8,
    type_name: []const u8,
) ?Built {
    @setEvalBranchQuota(4_000_000);
    if (comptime isUnionType(T) and key_fields.len != 0) return null;
    const list_opt: ?TypeList = comptime blk: {
        var l = TypeList{};
        if (!collectType(T, &l)) break :blk null;
        break :blk l;
    };
    const types = list_opt orelse return null;
    if (types.count != 1) return null;
    const scc = comptime computeSccs(types, @typeName(T));
    var set = TypeSet{ .count = 1 };
    set.scc_recursive = scc.recursive;
    set.scc_component = scc.component;
    set.scc_length = scc.length;
    set.scc_index = scc.index;
    set.scc_current_component = 0;
    if (scc.recursive[0]) {
        set.scc_placeholder = true;
        const placeholder = generateCompleteFor(T, key_fields, type_name, types, &set) orelse return null;
        set.scc_component_complete_hashes[0] = sccHashObjects(&[_][]const u8{placeholder.slice()});
        set.scc_placeholder = false;
        const object = generateCompleteFor(T, key_fields, type_name, types, &set) orelse return null;
        set.complete[0] = object;
        set.complete_hashes[0] = set.scc_component_complete_hashes[0];
        return object;
    }
    const object = generateCompleteFor(T, key_fields, type_name, types, &set) orelse return null;
    set.complete[0] = object;
    set.complete_hashes[0] = typeHash(object.slice());
    return object;
}

/// First 14 bytes of the MD5 of the serialized TypeObject.
pub fn typeHash(object: []const u8) [14]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(object, &digest, .{});
    return digest[0..14].*;
}

/// XTypes SCC hash (DDS-XTypes 1.3 §7.3.4.9.2): MD5 over the CDR2-encoded
/// sequence DHEADER, member count and aligned ordered TypeObjects. The hash
/// is the first 14 bytes of the digest.
fn sccHash(object: []const u8) [14]u8 {
    return sccHashObjects(&[_][]const u8{object});
}

/// Hash an ordered SCC member TypeObject list: MD5 over the CDR2 32-bit
/// member count followed by every serialized TypeObject.
pub fn sccHashObjects(objects: []const []const u8) [14]u8 {
    var body_len: usize = 4;
    for (objects) |object| body_len = std.mem.alignForward(usize, body_len, 4) + object.len;
    var md5 = std.crypto.hash.Md5.init(.{});
    var word: [4]u8 = undefined;
    std.mem.writeInt(u32, &word, @intCast(body_len), .little);
    md5.update(&word); // sequence DHEADER
    std.mem.writeInt(u32, &word, @intCast(objects.len), .little);
    md5.update(&word);
    var offset: usize = 4;
    for (objects) |object| {
        const padding = std.mem.alignForward(usize, offset, 4) - offset;
        md5.update((&[_]u8{0} ** 4)[0..padding]);
        md5.update(object);
        offset += padding + object.len;
    }
    var digest: [16]u8 = undefined;
    md5.final(&digest);
    return digest[0..14].*;
}

fn writeSccRef(b: *Builder, kind: u8, hash: [14]u8, length: i32, index: i32) void {
    b.putU8(TI_STRONGLY_CONNECTED_COMPONENT);
    const header = b.reserveU32();
    const start = b.out.len;
    b.putU8(kind);
    b.putBytes(&hash);
    b.putI32(length);
    b.putI32(index);
    b.patchU32(header, @intCast(b.out.len - start));
}

/// Emit the TypeIdentifier of a type in a recursive component.
fn writeSccIdentifier(b: *Builder, comptime complete: bool, set: *const TypeSet, index: usize) void {
    const component = set.scc_component[index];
    const hash = if (component == set.scc_current_component and set.scc_placeholder)
        [_]u8{0} ** 14
    else if (complete)
        set.scc_component_complete_hashes[@intCast(component)]
    else
        set.scc_component_hashes[@intCast(component)];
    writeSccRef(b, if (complete) EK_COMPLETE else EK_MINIMAL, hash, set.scc_length[index], set.scc_index[index]);
}

fn writeDependenciesMember(
    b: *Builder,
    comptime id: u32,
    kind: u8,
    object: []const u8,
    set: ?*const TypeSet,
    comptime complete: bool,
    identifier_hash: [14]u8,
    scc_length: i32,
    scc_index: i32,
) void {
    // EMHEADER: member id, must-understand clear, length code 4 (NEXTINT).
    b.putU32((id & 0x0FFFFFFF) | (@as(u32, 4) << 28));
    const member_length = b.reserveU32();
    const member_start = b.out.len;
    // TypeIdentifierWithDependencies (APPENDABLE).
    const deps_dheader = b.reserveU32();
    const deps_start = b.out.len;
    // TypeIdentifierWithSize (APPENDABLE).
    const with_size_dheader = b.reserveU32();
    const with_size_start = b.out.len;
    if (scc_length != 0) {
        writeSccRef(b, kind, identifier_hash, scc_length, scc_index);
    } else {
        b.putU8(kind);
        b.putBytes(&identifier_hash);
    }
    b.padTo(4);
    b.putU32(@intCast(object.len));
    b.patchU32(with_size_dheader, @intCast(b.out.len - with_size_start));
    const dep_count: usize = if (set) |s| s.count - 1 else 0;
    b.putI32(@intCast(dep_count));
    // dependent_typeids: sequence of APPENDABLE TypeIdentifierWithSize.
    const deps_seq_dheader = b.reserveU32();
    const deps_seq_start = b.out.len;
    b.putU32(@intCast(dep_count));
    if (set) |s| {
        var i: usize = 0;
        while (i + 1 < s.count) : (i += 1) {
            const dep_object = if (complete) s.complete[i].slice() else s.minimal[i].slice();
            const dep_hash = if (complete) s.complete_hashes[i] else s.hashes[i];
            const dep_dheader = b.reserveU32();
            const dep_start = b.out.len;
            if (s.scc_recursive[i]) {
                writeSccRef(b, kind, dep_hash, s.scc_length[i], s.scc_index[i]);
            } else {
                b.putU8(kind);
                b.putBytes(&dep_hash);
            }
            b.padTo(4);
            b.putU32(@intCast(dep_object.len));
            b.patchU32(dep_dheader, @intCast(b.out.len - dep_start));
        }
    }
    b.patchU32(deps_seq_dheader, @intCast(b.out.len - deps_seq_start));
    b.patchU32(deps_dheader, @intCast(b.out.len - deps_start));
    b.patchU32(member_length, @intCast(b.out.len - member_start));
}

/// Build a `TypeInformation` from serialized minimal and complete TypeObjects
/// without dependencies.
pub fn typeInformationFrom(minimal_object: []const u8, complete_object: []const u8) Built {
    var b = Builder{};
    const info_dheader = b.reserveU32();
    const info_start = b.out.len;
    writeDependenciesMember(&b, TYPE_INFO_MINIMAL_ID, EK_MINIMAL, minimal_object, null, false, typeHash(minimal_object), 0, 0);
    writeDependenciesMember(&b, TYPE_INFO_COMPLETE_ID, EK_COMPLETE, complete_object, null, true, typeHash(complete_object), 0, 0);
    b.patchU32(info_dheader, @intCast(b.out.len - info_start));
    return b.out;
}

/// Member kinds supported by the runtime dynamic TypeObject builder.
pub const RuntimeKind = enum {
    boolean,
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
    string,
    wchar,
    wstring,
    struct_type,
    enum_type,
    sequence,
    array,
    map_type,
    union_type,
};

pub const RuntimeMember = struct {
    name: []const u8,
    kind: RuntimeKind,
    /// Index into the `RuntimeType` list for `.struct_type`/`.enum_type`.
    nested: ?usize = null,
    /// Sequence/array element type.
    element_kind: RuntimeKind = .boolean,
    element_nested: ?usize = null,
    /// Sequence/map bound; 0 means unbounded.
    bound: u32 = 0,
    /// Fixed array length.
    array_length: u32 = 0,
    /// Map key and value types.
    key_kind: RuntimeKind = .boolean,
    key_nested: ?usize = null,
    value_kind: RuntimeKind = .boolean,
    value_nested: ?usize = null,
    key: bool = false,
    optional: bool = false,
};

pub const RuntimeEnumLiteral = struct {
    name: []const u8,
    value: i32,
};

pub const RuntimeUnionCase = struct {
    name: []const u8,
    labels: []const i32,
    member_kind: RuntimeKind,
    member_nested: ?usize = null,
};

pub const RuntimeType = union(enum) {
    struct_type: struct {
        name: []const u8,
        members: []const RuntimeMember,
    },
    enum_type: struct {
        name: []const u8,
        literals: []const RuntimeEnumLiteral,
        bit_bound: u16 = 32,
    },
    union_type: struct {
        name: []const u8,
        discriminator_kind: RuntimeKind,
        discriminator_nested: ?usize = null,
        cases: []const RuntimeUnionCase,
    },
};

fn runtimeTypeName(rt: RuntimeType) []const u8 {
    return switch (rt) {
        .struct_type => |value| value.name,
        .enum_type => |value| value.name,
        .union_type => |value| value.name,
    };
}

fn runtimePrimitiveKind(kind: RuntimeKind) ?u8 {
    return switch (kind) {
        .boolean => TK_BOOLEAN,
        .int8 => TK_CHAR8,
        .uint8 => TK_BYTE,
        .int16 => TK_INT16,
        .uint16 => TK_UINT16,
        .int32 => TK_INT32,
        .uint32 => TK_UINT32,
        .int64 => TK_INT64,
        .uint64 => TK_UINT64,
        .float32 => TK_FLOAT32,
        .float64 => TK_FLOAT64,
        .float128 => TK_FLOAT128,
        .wchar => TK_CHAR16,
        .string, .wstring, .struct_type, .enum_type, .sequence, .array, .map_type, .union_type => null,
    };
}

fn runtimeKindIsHash(kind: RuntimeKind) bool {
    return kind == .struct_type or kind == .enum_type or kind == .union_type;
}

fn writeRuntimeTypeRef(
    b: *Builder,
    kind: RuntimeKind,
    nested: ?usize,
    bound: u32,
    minimal_hashes: []const [14]u8,
    complete_hashes: []const [14]u8,
    complete: bool,
) void {
    if (runtimeKindIsHash(kind)) {
        const index = nested orelse return;
        b.putU8(if (complete) EK_COMPLETE else EK_MINIMAL);
        b.putBytes(if (complete) &complete_hashes[index] else &minimal_hashes[index]);
        return;
    }
    if (runtimePrimitiveKind(kind)) |primitive| {
        b.putU8(primitive);
    } else if (kind == .wstring) {
        if (bound <= 255) {
            b.putU8(TI_STRING16_SMALL);
            b.putU8(@intCast(bound));
        } else {
            b.putU8(TI_STRING16_LARGE);
            b.putU32(bound);
        }
    } else {
        if (bound <= 255) {
            b.putU8(TI_STRING8_SMALL);
            b.putU8(@intCast(bound));
        } else {
            b.putU8(TI_STRING8_LARGE);
            b.putU32(bound);
        }
    }
}

fn writeRuntimeTypeIdentifier(
    b: *Builder,
    member: RuntimeMember,
    minimal_hashes: []const [14]u8,
    complete_hashes: []const [14]u8,
    complete: bool,
) void {
    switch (member.kind) {
        .sequence => {
            const small = member.bound <= 255;
            b.putU8(if (small) TI_PLAIN_SEQUENCE_SMALL else TI_PLAIN_SEQUENCE_LARGE);
            b.putU8(if (runtimeKindIsHash(member.element_kind))
                (if (complete) EK_COMPLETE else EK_MINIMAL)
            else
                EK_BOTH);
            b.putU16(TRY_CONSTRUCT1);
            if (small) {
                b.putU8(@intCast(member.bound));
            } else {
                b.putU32(member.bound);
            }
            writeRuntimeTypeRef(b, member.element_kind, member.element_nested, 0, minimal_hashes, complete_hashes, complete);
        },
        .array => {
            const small = member.array_length <= 255;
            b.putU8(if (small) TI_PLAIN_ARRAY_SMALL else TI_PLAIN_ARRAY_LARGE);
            b.putU8(if (runtimeKindIsHash(member.element_kind))
                (if (complete) EK_COMPLETE else EK_MINIMAL)
            else
                EK_BOTH);
            b.putU16(TRY_CONSTRUCT1);
            b.putU32(1); // one dimension
            if (small) {
                b.putU8(@intCast(member.array_length));
            } else {
                b.putU32(member.array_length);
            }
            writeRuntimeTypeRef(b, member.element_kind, member.element_nested, 0, minimal_hashes, complete_hashes, complete);
        },
        .map_type => {
            const small = member.bound <= 255;
            b.putU8(if (small) TI_PLAIN_MAP_SMALL else TI_PLAIN_MAP_LARGE);
            b.putU8(if (runtimeKindIsHash(member.key_kind) or runtimeKindIsHash(member.value_kind))
                (if (complete) EK_COMPLETE else EK_MINIMAL)
            else
                EK_BOTH);
            b.putU16(TRY_CONSTRUCT1);
            if (small) {
                b.putU8(@intCast(member.bound));
            } else {
                b.putU32(member.bound);
            }
            writeRuntimeTypeRef(b, member.value_kind, member.value_nested, 0, minimal_hashes, complete_hashes, complete);
            b.putU16(TRY_CONSTRUCT1); // key_flags
            writeRuntimeTypeRef(b, member.key_kind, member.key_nested, 0, minimal_hashes, complete_hashes, complete);
        },
        else => writeRuntimeTypeRef(b, member.kind, member.nested, member.bound, minimal_hashes, complete_hashes, complete),
    }
}

fn buildRuntimeMinimalStruct(
    members: []const RuntimeMember,
    minimal_hashes: []const [14]u8,
    complete_hashes: []const [14]u8,
) ?Built {
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_STRUCTURE);
    b.putU16(IS_FINAL);
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(TK_NONE);
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(members.len));
    for (members, 0..) |member, index| {
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(@intCast(index));
        var member_flags: u16 = TRY_CONSTRUCT1;
        if (member.optional) member_flags |= IS_OPTIONAL;
        if (member.key) member_flags |= IS_KEY | IS_MUST_UNDERSTAND;
        b.putU16(member_flags);
        writeRuntimeTypeIdentifier(&b, member, minimal_hashes, complete_hashes, false);
        b.putBytes(&nameHash(member.name));
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn buildRuntimeCompleteStruct(
    name: []const u8,
    members: []const RuntimeMember,
    minimal_hashes: []const [14]u8,
    complete_hashes: []const [14]u8,
) ?Built {
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_STRUCTURE);
    b.putU16(IS_FINAL);
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(TK_NONE);
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(name.len + 1));
    b.putBytes(name);
    b.putU8(0);
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(members.len));
    for (members, 0..) |member, index| {
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(@intCast(index));
        var member_flags: u16 = TRY_CONSTRUCT1;
        if (member.optional) member_flags |= IS_OPTIONAL;
        if (member.key) member_flags |= IS_KEY | IS_MUST_UNDERSTAND;
        b.putU16(member_flags);
        writeRuntimeTypeIdentifier(&b, member, minimal_hashes, complete_hashes, true);
        b.putU32(@intCast(member.name.len + 1));
        b.putBytes(member.name);
        b.putU8(0);
        b.putU8(0); // ann_builtin absent
        b.putU8(0); // ann_custom absent
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn buildRuntimeMinimalEnum(bit_bound: u16, literals: []const RuntimeEnumLiteral) ?Built {
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_ENUM);
    b.putU16(IS_FINAL);
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU16(bit_bound);
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(literals.len));
    for (literals) |literal| {
        b.padTo(4);
        const literal_dheader = b.reserveU32();
        const literal_start = b.out.len;
        const common_dheader = b.reserveU32();
        const common_start = b.out.len;
        b.putI32(literal.value);
        b.putU16(0);
        b.patchU32(common_dheader, @intCast(b.out.len - common_start));
        b.putBytes(&nameHash(literal.name));
        b.patchU32(literal_dheader, @intCast(b.out.len - literal_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn buildRuntimeCompleteEnum(
    name: []const u8,
    bit_bound: u16,
    literals: []const RuntimeEnumLiteral,
) ?Built {
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_ENUM);
    b.putU16(IS_FINAL);
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU16(bit_bound);
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(name.len + 1));
    b.putBytes(name);
    b.putU8(0);
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(literals.len));
    for (literals) |literal| {
        b.padTo(4);
        const literal_dheader = b.reserveU32();
        const literal_start = b.out.len;
        const common_dheader = b.reserveU32();
        const common_start = b.out.len;
        b.putI32(literal.value);
        b.putU16(0);
        b.patchU32(common_dheader, @intCast(b.out.len - common_start));
        b.putU32(@intCast(literal.name.len + 1));
        b.putBytes(literal.name);
        b.putU8(0);
        b.putU8(0); // ann_builtin absent
        b.putU8(0); // ann_custom absent
        b.patchU32(literal_dheader, @intCast(b.out.len - literal_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn buildRuntimeMinimalUnion(
    discriminator_kind: RuntimeKind,
    discriminator_nested: ?usize,
    cases: []const RuntimeUnionCase,
    minimal_hashes: []const [14]u8,
    complete_hashes: []const [14]u8,
) ?Built {
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_MINIMAL);
    b.putU8(TK_UNION);
    b.putU16(IS_FINAL);
    // MinimalUnionHeader (APPENDABLE): empty MinimalTypeDetail.
    const header_dheader = b.reserveU32();
    b.patchU32(header_dheader, 0);
    // MinimalDiscriminatorMember (APPENDABLE).
    const disc_dheader = b.reserveU32();
    const disc_start = b.out.len;
    b.putU16(TRY_CONSTRUCT1 | IS_MUST_UNDERSTAND);
    writeRuntimeTypeRef(&b, discriminator_kind, discriminator_nested, 0, minimal_hashes, complete_hashes, false);
    b.patchU32(disc_dheader, @intCast(b.out.len - disc_start));
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(cases.len));
    for (cases, 0..) |case, index| {
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(@intCast(index));
        b.putU16(TRY_CONSTRUCT1);
        writeRuntimeTypeRef(&b, case.member_kind, case.member_nested, 0, minimal_hashes, complete_hashes, false);
        b.padTo(4);
        b.putU32(@intCast(case.labels.len));
        for (case.labels) |label| b.putI32(label);
        b.putBytes(&nameHash(case.name));
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn buildRuntimeCompleteUnion(
    name: []const u8,
    discriminator_kind: RuntimeKind,
    discriminator_nested: ?usize,
    cases: []const RuntimeUnionCase,
    minimal_hashes: []const [14]u8,
    complete_hashes: []const [14]u8,
) ?Built {
    var b = Builder{};
    const object_dheader = b.reserveU32();
    const object_start = b.out.len;
    b.putU8(EK_COMPLETE);
    b.putU8(TK_UNION);
    b.putU16(IS_FINAL);
    // CompleteUnionHeader (APPENDABLE) with CompleteTypeDetail (FINAL).
    const header_dheader = b.reserveU32();
    const header_start = b.out.len;
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.putU32(@intCast(name.len + 1));
    b.putBytes(name);
    b.putU8(0);
    b.patchU32(header_dheader, @intCast(b.out.len - header_start));
    // CompleteDiscriminatorMember (APPENDABLE).
    const disc_dheader = b.reserveU32();
    const disc_start = b.out.len;
    b.putU16(TRY_CONSTRUCT1 | IS_MUST_UNDERSTAND);
    writeRuntimeTypeRef(&b, discriminator_kind, discriminator_nested, 0, minimal_hashes, complete_hashes, true);
    b.putU8(0); // ann_builtin absent
    b.putU8(0); // ann_custom absent
    b.patchU32(disc_dheader, @intCast(b.out.len - disc_start));
    b.padTo(4);
    const seq_dheader = b.reserveU32();
    const seq_start = b.out.len;
    b.putU32(@intCast(cases.len));
    for (cases, 0..) |case, index| {
        b.padTo(4);
        const member_dheader = b.reserveU32();
        const member_start = b.out.len;
        b.putU32(@intCast(index));
        b.putU16(TRY_CONSTRUCT1);
        writeRuntimeTypeRef(&b, case.member_kind, case.member_nested, 0, minimal_hashes, complete_hashes, true);
        b.padTo(4);
        b.putU32(@intCast(case.labels.len));
        for (case.labels) |label| b.putI32(label);
        b.putU32(@intCast(case.name.len + 1));
        b.putBytes(case.name);
        b.putU8(0);
        b.putU8(0); // ann_builtin absent
        b.putU8(0); // ann_custom absent
        b.patchU32(member_dheader, @intCast(b.out.len - member_start));
    }
    b.patchU32(seq_dheader, @intCast(b.out.len - seq_start));
    b.patchU32(object_dheader, @intCast(b.out.len - object_start));
    return b.out;
}

fn runtimeAlign(offset: usize, alignment: usize) usize {
    const remainder = offset % alignment;
    return if (remainder == 0) offset else offset + (alignment - remainder);
}

/// Maximum XCDR1 size for a runtime type descriptor, mirroring
/// `cdr.maxSerializedSize` for comptime types.
fn runtimeSizeAt(
    types: []const RuntimeType,
    kind: RuntimeKind,
    nested: ?usize,
    offset: usize,
    depth: usize,
) ?usize {
    if (depth > 64) return null;
    return switch (kind) {
        .boolean => runtimeAlign(offset, 1) + 1,
        .int8, .uint8 => offset + 1,
        .int16, .uint16 => runtimeAlign(offset, 2) + 2,
        .int32, .uint32, .float32 => runtimeAlign(offset, 4) + 4,
        .int64, .uint64, .float64 => runtimeAlign(offset, 8) + 8,
        .float128 => runtimeAlign(offset, 8) + 16,
        .wchar => runtimeAlign(offset, 2) + 2,
        .string, .wstring => null,
        .enum_type => runtimeAlign(offset, 4) + 4,
        .struct_type => blk: {
            const index = nested orelse break :blk null;
            if (index >= types.len) break :blk null;
            const members = types[index].struct_type.members;
            var current = offset;
            for (members) |member| {
                if (member.optional) break :blk null;
                switch (member.kind) {
                    .sequence, .map_type => break :blk null,
                    .array => {
                        var i: u32 = 0;
                        while (i < member.array_length) : (i += 1) {
                            current = runtimeSizeAt(types, member.element_kind, member.element_nested, current, depth + 1) orelse break :blk null;
                        }
                    },
                    else => {
                        current = runtimeSizeAt(types, member.kind, member.nested, current, depth + 1) orelse break :blk null;
                    },
                }
            }
            break :blk current;
        },
        .union_type => blk: {
            const index = nested orelse break :blk null;
            if (index >= types.len) break :blk null;
            const value = types[index].union_type;
            const tag_end = runtimeSizeAt(types, value.discriminator_kind, value.discriminator_nested, offset, depth + 1) orelse break :blk null;
            var max_end = tag_end;
            for (value.cases) |case| {
                const end = runtimeSizeAt(types, case.member_kind, case.member_nested, tag_end, depth + 1) orelse break :blk null;
                if (end > max_end) max_end = end;
            }
            break :blk max_end;
        },
        else => null,
    };
}

/// Build minimal/complete TypeObjects and TypeInformation for a dependency-
/// ordered dynamic type list (nested structs first, root last). Returns null
/// when the descriptors do not fit the fixed builder buffer or reference a
/// forward dependency.
pub fn buildRuntimeOwned(
    gpa: std.mem.Allocator,
    types: []const RuntimeType,
) !?Owned {
    if (types.len == 0 or types.len > MAX_TYPE_SET) return null;
    for (types, 0..) |rt, type_index| {
        var estimate: usize = 64 + runtimeTypeName(rt).len;
        switch (rt) {
            .struct_type => |value| for (value.members) |member| {
                estimate += 64 + member.name.len * 2;
                switch (member.kind) {
                    .struct_type, .enum_type => {
                        const nested = member.nested orelse return null;
                        if (nested >= type_index) return null;
                    },
                    .sequence, .array => if (runtimeKindIsHash(member.element_kind)) {
                        const nested = member.element_nested orelse return null;
                        if (nested >= type_index) return null;
                    },
                    .map_type => {
                        if (runtimeKindIsHash(member.key_kind)) {
                            const nested = member.key_nested orelse return null;
                            if (nested >= type_index) return null;
                        }
                        if (runtimeKindIsHash(member.value_kind)) {
                            const nested = member.value_nested orelse return null;
                            if (nested >= type_index) return null;
                        }
                    },
                    else => {},
                }
            },
            .enum_type => |value| for (value.literals) |literal| {
                estimate += 32 + literal.name.len * 2;
            },
            .union_type => |value| {
                if (runtimeKindIsHash(value.discriminator_kind)) {
                    const nested = value.discriminator_nested orelse return null;
                    if (nested >= type_index) return null;
                }
                for (value.cases) |case| {
                    estimate += 64 + case.name.len * 2 + case.labels.len * 4;
                    if (runtimeKindIsHash(case.member_kind)) {
                        const nested = case.member_nested orelse return null;
                        if (nested >= type_index) return null;
                    }
                }
            },
        }
        if (estimate > 2048) return null;
    }

    var minimal_objects: [MAX_TYPE_SET]Built = undefined;
    var complete_objects: [MAX_TYPE_SET]Built = undefined;
    var hashes: [MAX_TYPE_SET][14]u8 = undefined;
    var complete_hashes: [MAX_TYPE_SET][14]u8 = undefined;
    for (types, 0..) |rt, index| {
        const minimal = switch (rt) {
            .struct_type => |value| buildRuntimeMinimalStruct(
                value.members,
                hashes[0..index],
                complete_hashes[0..index],
            ),
            .enum_type => |value| buildRuntimeMinimalEnum(value.bit_bound, value.literals),
            .union_type => |value| buildRuntimeMinimalUnion(
                value.discriminator_kind,
                value.discriminator_nested,
                value.cases,
                hashes[0..index],
                complete_hashes[0..index],
            ),
        } orelse return null;
        minimal_objects[index] = minimal;
        hashes[index] = typeHash(minimal.slice());
        const complete = switch (rt) {
            .struct_type => |value| buildRuntimeCompleteStruct(
                value.name,
                value.members,
                hashes[0..index],
                complete_hashes[0..index],
            ),
            .enum_type => |value| buildRuntimeCompleteEnum(
                value.name,
                value.bit_bound,
                value.literals,
            ),
            .union_type => |value| buildRuntimeCompleteUnion(
                value.name,
                value.discriminator_kind,
                value.discriminator_nested,
                value.cases,
                hashes[0..index],
                complete_hashes[0..index],
            ),
        } orelse return null;
        complete_objects[index] = complete;
        complete_hashes[index] = typeHash(complete.slice());
    }

    var set = TypeSet{ .count = types.len };
    for (0..types.len) |index| {
        set.minimal[index] = minimal_objects[index];
        set.complete[index] = complete_objects[index];
        set.hashes[index] = hashes[index];
        set.complete_hashes[index] = complete_hashes[index];
    }
    const information = typeInformationSet(&set);

    var owned = Owned{};
    errdefer owned.deinit(gpa);
    owned.information = try gpa.dupe(u8, information.slice());
    for (0..types.len) |index| {
        owned.objects[owned.object_count] = try gpa.dupe(u8, minimal_objects[index].slice());
        owned.hashes[owned.object_count] = hashes[index];
        owned.object_count += 1;
        owned.objects[owned.object_count] = try gpa.dupe(u8, complete_objects[index].slice());
        owned.hashes[owned.object_count] = complete_hashes[index];
        owned.object_count += 1;
    }
    owned.root_object = owned.objects[(types.len - 1) * 2];
    owned.root_hash = hashes[types.len - 1];
    const root = types[types.len - 1];
    const root_kind: RuntimeKind = switch (root) {
        .struct_type => .struct_type,
        .enum_type => .enum_type,
        .union_type => .union_type,
    };
    if (runtimeSizeAt(types, root_kind, types.len - 1, 0, 0)) |payload_size| {
        if (std.math.cast(u32, payload_size)) |size| {
            owned.type_max_size = size + @as(u32, @intCast(cdr.ENCAPSULATION_SIZE));
        }
    }
    return owned;
}

/// Build a registration for a single flat dynamic struct.
pub fn buildRuntimeStructOwned(
    gpa: std.mem.Allocator,
    type_name: []const u8,
    members: []const RuntimeMember,
) !?Owned {
    const types = [_]RuntimeType{.{ .struct_type = .{ .name = type_name, .members = members } }};
    return buildRuntimeOwned(gpa, &types);
}

/// Build a `TypeInformation` for a type set, including nested dependencies.
pub fn typeInformationSet(set: *const TypeSet) Built {
    var b = Builder{};
    const info_dheader = b.reserveU32();
    const info_start = b.out.len;
    const root = set.count - 1;
    writeDependenciesMember(&b, TYPE_INFO_MINIMAL_ID, EK_MINIMAL, set.rootMinimal(), set, false, set.hashes[root], set.scc_length[root], set.scc_index[root]);
    writeDependenciesMember(&b, TYPE_INFO_COMPLETE_ID, EK_COMPLETE, set.rootComplete(), set, true, set.complete_hashes[root], set.scc_length[root], set.scc_index[root]);
    b.patchU32(info_dheader, @intCast(b.out.len - info_start));
    return b.out;
}

/// Everything an endpoint needs to advertise a type and serve it through the
/// TypeLookup service.
pub const Registration = struct {
    /// Serialized `TypeInformation` (PID_TYPE_INFORMATION payload).
    information: []const u8,
    /// Serialized minimal root `TypeObject`, including its DHEADER.
    object: []const u8,
    /// First 14 bytes of the MD5 of `object`.
    hash: [14]u8,
    /// All TypeObjects to serve (minimal and complete, root and dependencies).
    objects: []const []const u8 = &.{},
    hashes: []const [14]u8 = &.{},
    scc_lengths: []const i32 = &.{},
    scc_indexes: []const i32 = &.{},
    /// Maximum serialized sample size including the 4-byte encapsulation
    /// header, or 0 when the type contains variable-size members.
    type_max_size: u32 = 0,
    /// SCC length/index when the root type is in a recursive component.
    scc_length: i32 = 0,
    scc_index: i32 = 0,
};

/// Heap-owned registration buffers. The typed API keeps one alive while the
/// participant copies what it needs.
pub const Owned = struct {
    information: []u8 = &.{},
    objects: [MAX_TYPE_SET * 2][]u8 = undefined,
    hashes: [MAX_TYPE_SET * 2][14]u8 = undefined,
    object_scc_lengths: [MAX_TYPE_SET * 2]i32 = undefined,
    object_scc_indexes: [MAX_TYPE_SET * 2]i32 = undefined,
    object_count: usize = 0,
    root_object: []u8 = &.{},
    root_hash: [14]u8 = undefined,
    root_scc_length: i32 = 0,
    root_scc_index: i32 = 0,
    type_max_size: u32 = 0,

    pub fn deinit(self: *Owned, gpa: std.mem.Allocator) void {
        gpa.free(self.information);
        for (self.objects[0..self.object_count]) |object| gpa.free(object);
    }

    pub fn registration(self: *const Owned) Registration {
        return .{
            .information = self.information,
            .object = self.root_object,
            .hash = self.root_hash,
            .objects = self.objects[0..self.object_count],
            .hashes = self.hashes[0..self.object_count],
            .scc_lengths = self.object_scc_lengths[0..self.object_count],
            .scc_indexes = self.object_scc_indexes[0..self.object_count],
            .type_max_size = self.type_max_size,
            .scc_length = self.root_scc_length,
            .scc_index = self.root_scc_index,
        };
    }
};

/// Build a heap-owned registration for `T` with the runtime `type_name`.
pub fn buildOwned(
    gpa: std.mem.Allocator,
    comptime T: type,
    comptime key_fields: []const []const u8,
    type_name: []const u8,
) !?Owned {
    var set = buildTypeSet(T, key_fields, type_name) orelse return null;
    const information = typeInformationSet(&set);
    var owned = Owned{};
    errdefer owned.deinit(gpa);
    if (cdr.maxSerializedSize(T)) |payload_size| {
        owned.type_max_size = payload_size + @as(u32, @intCast(cdr.ENCAPSULATION_SIZE));
    }
    owned.information = try gpa.dupe(u8, information.slice());
    var i: usize = 0;
    while (i < set.count) : (i += 1) {
        const scc_length: i32 = if (set.scc_recursive[i]) set.scc_length[i] else 0;
        const scc_index: i32 = if (set.scc_recursive[i]) set.scc_index[i] else 0;
        owned.objects[owned.object_count] = try gpa.dupe(u8, set.minimal[i].slice());
        owned.hashes[owned.object_count] = set.hashes[i];
        owned.object_scc_lengths[owned.object_count] = scc_length;
        owned.object_scc_indexes[owned.object_count] = scc_index;
        owned.object_count += 1;
        owned.objects[owned.object_count] = try gpa.dupe(u8, set.complete[i].slice());
        owned.hashes[owned.object_count] = set.complete_hashes[i];
        owned.object_scc_lengths[owned.object_count] = scc_length;
        owned.object_scc_indexes[owned.object_count] = scc_index;
        owned.object_count += 1;
    }
    owned.root_object = owned.objects[(set.count - 1) * 2];
    owned.root_hash = set.hashes[set.count - 1];
    if (set.scc_recursive[set.count - 1]) {
        owned.root_scc_length = set.scc_length[set.count - 1];
        owned.root_scc_index = set.scc_index[set.count - 1];
    }
    return owned;
}

/// A parsed TypeLookup `getTypes` request.
pub const TypeLookupRequest = struct {
    /// Encapsulation header of the request payload, copied into the reply.
    encapsulation: [4]u8,
    /// Serialized RPC SampleIdentity (16-byte GUID + 8-byte sequence number)
    /// copied verbatim into the reply header.
    request_id: [24]u8,
    ids: [16]TypeIdRef = undefined,
    id_count: usize = 0,
};

const TYPE_LOOKUP_GET_TYPES: i32 = 0x018252d3;
const TYPE_LOOKUP_TYPE_IDS_MEMBER: u32 = 0x0C536065;
const TYPE_LOOKUP_TYPES_MEMBER: u32 = 0x02804AD1;
const TYPE_LOOKUP_COMPLETE_TO_MINIMAL_MEMBER: u32 = 0x0B8E6577;

/// Parse the payload of a `TypeLookup_getTypes` request.
pub fn parseTypeLookupRequest(data: []const u8) ?TypeLookupRequest {
    if (data.len < 4) return null;
    var req = TypeLookupRequest{
        .encapsulation = data[0..4].*,
        .request_id = undefined,
    };
    // CDR alignment is relative to the first byte after the encapsulation
    // header.
    var c = Cursor{ .data = data[4..] };
    const guid = c.readBytes(24) catch return null;
    @memcpy(&req.request_id, guid);
    const name_len = c.readU32() catch return null;
    if (name_len > c.data.len) return null;
    c.pos += std.mem.alignForward(usize, name_len, 4);
    // TypeLookup_Call (MUTABLE).
    _ = c.readU32() catch return null; // DHEADER
    const call_disc = c.readU32() catch return null;
    if (@as(i32, @bitCast(call_disc)) != TYPE_LOOKUP_GET_TYPES) return null;
    // TypeLookup_getTypes_In (MUTABLE).
    _ = c.readU32() catch return null; // DHEADER
    const emheader = c.readU32() catch return null;
    if ((emheader & 0x0FFFFFFF) != TYPE_LOOKUP_TYPE_IDS_MEMBER) return null;
    _ = c.readU32() catch return null; // sequence DHEADER
    const count = c.readU32() catch return null;
    if (count > req.ids.len) return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const id = readTypeIdentifier(&c) catch return null;
        switch (id) {
            .hash => |h| {
                if (h.kind == EK_MINIMAL or h.kind == EK_COMPLETE) {
                    req.ids[req.id_count] = .{ .hash = h.bytes, .kind = h.kind };
                    req.id_count += 1;
                }
            },
            .scc => |scc| {
                if (scc.kind == EK_MINIMAL or scc.kind == EK_COMPLETE) {
                    req.ids[req.id_count] = .{
                        .hash = scc.bytes,
                        .kind = scc.kind,
                        .scc_length = scc.length,
                        .scc_index = scc.index,
                    };
                    req.id_count += 1;
                }
            },
            else => {},
        }
    }
    return req;
}

/// A TypeIdentifier referencing a hash-based or SCC TypeObject.
pub const TypeIdRef = struct {
    hash: [14]u8,
    kind: u8 = EK_MINIMAL,
    /// Non-zero for an SCC member identifier.
    scc_length: i32 = 0,
    scc_index: i32 = 0,
};

/// Build a `TypeLookup_getTypes` request payload.
pub fn buildTypeLookupRequest(
    request_id: [24]u8,
    instance_name: []const u8,
    ids: []const TypeIdRef,
) Built {
    var b = Builder{};
    b.putBytes(&[_]u8{ 0x00, 0x07, 0x00, 0x00 });
    b.putBytes(&request_id);
    b.putU32(@intCast(instance_name.len + 1));
    b.putBytes(instance_name);
    b.putU8(0);
    b.padTo(4);
    const call_dheader = b.reserveU32();
    b.putI32(TYPE_LOOKUP_GET_TYPES);
    const get_dheader = b.reserveU32();
    b.putU32(TYPE_LOOKUP_TYPE_IDS_MEMBER | (@as(u32, 5) << 28));
    const seq_dheader = b.reserveU32();
    b.putU32(@intCast(ids.len));
    const body_start = b.out.len;
    for (ids) |id| {
        // CDR sequence elements are packed: a struct element does not add
        // alignment of its own, only its members do.
        if (id.scc_length != 0) {
            writeSccRef(&b, id.kind, id.hash, id.scc_length, id.scc_index);
        } else {
            b.putU8(id.kind);
            b.putBytes(&id.hash);
        }
    }
    const seq_len: usize = 4 + (b.out.len - body_start);
    b.patchU32(seq_dheader, @intCast(seq_len));
    const get_len: usize = 4 + 4 + seq_len; // EMHEADER + sequence DHEADER + body
    b.patchU32(get_dheader, @intCast(get_len));
    const call_len: usize = 4 + 4 + get_len; // discriminant + getTypes DHEADER + body
    b.patchU32(call_dheader, @intCast(call_len));
    return b.out;
}

pub const TypeObjectPair = struct {
    hash: [14]u8,
    kind: u8 = 0,
    scc_length: i32 = 0,
    scc_index: i32 = 0,
    /// Serialized minimal TypeObject, including its DHEADER.
    object: []const u8,
};

/// Build a `TypeLookup_getTypes` reply for the requested type objects.
pub fn buildTypeLookupReply(request: TypeLookupRequest, pairs: []const TypeObjectPair) Built {
    return buildTypeLookupReplyWithMappings(request, pairs, &.{});
}

pub fn buildTypeLookupReplyWithMappings(request: TypeLookupRequest, pairs: []const TypeObjectPair, mappings: []const complete_to_minimal.Mapping) Built {
    var b = Builder{};
    // Keep the request's representation identifier but zero the options:
    // CycloneDDS sends its requests with options 0x0001 and rejects replies
    // that echo them.
    b.putBytes(&[_]u8{ request.encapsulation[0], request.encapsulation[1], 0, 0 });
    // ReplyHeader (FINAL).
    b.putBytes(&request.request_id);
    b.putU32(0); // remoteEx = REMOTE_EX_OK
    // TypeLookup_Return (MUTABLE).
    const ret_dheader = b.reserveU32();
    const ret_start = b.out.len;
    b.putI32(TYPE_LOOKUP_GET_TYPES);
    // TypeLookup_getTypes_Result (MUTABLE).
    const result_dheader = b.reserveU32();
    const result_start = b.out.len;
    b.putI32(0); // DDS_RETCODE_OK
    // TypeLookup_getTypes_Out (MUTABLE).
    const out_dheader = b.reserveU32();
    const out_start = b.out.len;
    // types: sequence<TypeIdentifierTypeObjectPair> (LC=ALSO_NEXTINT).
    b.putU32(TYPE_LOOKUP_TYPES_MEMBER | (@as(u32, 5) << 28));
    const types_dheader = b.reserveU32();
    const types_start = b.out.len;
    b.putU32(@intCast(pairs.len));
    for (pairs) |pair| {
        const kind: u8 = if (pair.kind != 0)
            pair.kind
        else if (pair.object.len >= 5 and pair.object[4] == EK_COMPLETE)
            EK_COMPLETE
        else
            EK_MINIMAL;
        if (pair.scc_length != 0) {
            writeSccRef(&b, kind, pair.hash, pair.scc_length, pair.scc_index);
        } else {
            b.putU8(kind);
            b.putBytes(&pair.hash);
        }
        b.padTo(4);
        b.putBytes(pair.object);
    }
    b.patchU32(types_dheader, @intCast(b.out.len - types_start));
    // complete_to_minimal: packed TypeIdentifierPair sequence.
    b.putU32(TYPE_LOOKUP_COMPLETE_TO_MINIMAL_MEMBER | (@as(u32, 5) << 28));
    const minimal_dheader = b.reserveU32();
    const minimal_start = b.out.len;
    b.putU32(@intCast(mappings.len));
    for (mappings) |mapping| {
        for ([_]TypeIdRef{ mapping.complete, mapping.minimal }) |id| {
            if (id.scc_length != 0) {
                writeSccRef(&b, id.kind, id.hash, id.scc_length, id.scc_index);
            } else {
                b.putU8(id.kind);
                b.putBytes(&id.hash);
            }
        }
    }
    b.patchU32(minimal_dheader, @intCast(b.out.len - minimal_start));
    b.patchU32(out_dheader, @intCast(b.out.len - out_start));
    b.patchU32(result_dheader, @intCast(b.out.len - result_start));
    b.patchU32(ret_dheader, @intCast(b.out.len - ret_start));
    return b.out;
}

pub const ParsedPair = struct {
    kind: u8 = EK_MINIMAL,
    hash: [14]u8,
    scc_length: i32 = 0,
    scc_index: i32 = 0,
    /// Serialized TypeObject (DHEADER + body), borrowed from the input.
    object: []const u8,
};

pub const ParsedReply = struct {
    pairs: [8]ParsedPair = undefined,
    count: usize = 0,
    mappings: [32]complete_to_minimal.Mapping = undefined,
    mapping_count: usize = 0,
};

/// Parse a `TypeLookup_getTypes` reply payload and collect its TypeObjects
/// and complete-to-minimal identifier mappings.
pub fn parseTypeLookupReply(data: []const u8) ?ParsedReply {
    if (data.len < 4) return null;
    var c = Cursor{ .data = data[4..] };
    _ = c.readBytes(24) catch return null;
    _ = c.readU16() catch return null;
    _ = c.readU32() catch return null;
    const return_disc = c.readU32() catch return null;
    if (@as(i32, @bitCast(return_disc)) != TYPE_LOOKUP_GET_TYPES) return null;
    _ = c.readU32() catch return null;
    const result_disc = c.readU32() catch return null;
    if (result_disc != 0) return null;
    const out_len = c.readU32() catch return null;
    if (out_len > c.data.len - c.pos) return null;
    const out_end = c.pos + out_len;
    c.data = c.data[0..out_end];

    var reply = ParsedReply{};
    while (c.pos < out_end) {
        const em = c.readU32() catch return null;
        const member = em & 0x0FFFFFFF;
        const lc = (em >> 28) & 0x7;
        if (member == TYPE_LOOKUP_TYPES_MEMBER) {
            if (lc != 5) return null;
            const seq_len = c.readU32() catch return null;
            if (seq_len > c.data.len - c.pos) return null;
            const seq_end = c.pos + seq_len;
            const outer_data = c.data;
            c.data = c.data[0..seq_end];
            const count = c.readU32() catch return null;
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                // Sequence elements are packed; the TypeObject member aligns
                // itself to 4 after the TypeIdentifier.
                const id = readTypeIdentifier(&c) catch return null;
                c.padTo(4) catch return null;
                const object_start = c.pos;
                const object_len = c.readU32() catch return null;
                const object_end = c.pos + object_len;
                if (object_end > c.data.len) return null;
                c.pos = object_end;
                if (reply.count < reply.pairs.len) {
                    switch (id) {
                        .hash => |h| {
                            if (h.kind == EK_MINIMAL or h.kind == EK_COMPLETE) {
                                reply.pairs[reply.count] = .{
                                    .kind = h.kind,
                                    .hash = h.bytes,
                                    .object = c.data[object_start..object_end],
                                };
                                reply.count += 1;
                            }
                        },
                        .scc => |scc| {
                            if (scc.kind == EK_MINIMAL or scc.kind == EK_COMPLETE) {
                                reply.pairs[reply.count] = .{
                                    .kind = scc.kind,
                                    .hash = scc.bytes,
                                    .scc_length = scc.length,
                                    .scc_index = scc.index,
                                    .object = c.data[object_start..object_end],
                                };
                                reply.count += 1;
                            }
                        },
                        else => {},
                    }
                }
            }
            if (c.pos != seq_end) return null;
            c.data = outer_data;
        } else if (member == TYPE_LOOKUP_COMPLETE_TO_MINIMAL_MEMBER) {
            if (lc != 5) return null;
            const seq_len = c.readU32() catch return null;
            if (seq_len > c.data.len - c.pos) return null;
            const seq_end = c.pos + seq_len;
            const outer_data = c.data;
            c.data = c.data[0..seq_end];
            const count = c.readU32() catch return null;
            for (0..count) |_| {
                const complete = readTypeIdentifier(&c) catch return null;
                const minimal = readTypeIdentifier(&c) catch return null;
                if (reply.mapping_count < reply.mappings.len) {
                    if (typeIdRef(complete, EK_COMPLETE)) |from| {
                        if (typeIdRef(minimal, EK_MINIMAL)) |to| {
                            reply.mappings[reply.mapping_count] = .{ .complete = from, .minimal = to };
                            reply.mapping_count += 1;
                        }
                    }
                }
            }
            if (c.pos != seq_end) return null;
            c.data = outer_data;
        } else {
            const msz: usize = switch (lc) {
                0 => 1,
                1 => 2,
                2 => 4,
                3 => 8,
                4 => c.readU32() catch return null,
                5, 6, 7 => blk: {
                    // The length is the member's own DHEADER; peek without
                    // consuming it so the skip covers the whole member.
                    const start = c.pos;
                    const header = c.readU32() catch return null;
                    c.pos = start;
                    const multiplier: usize = if (lc == 5) 1 else @as(usize, 1) << @intCast(lc - 4);
                    break :blk @as(usize, header) * multiplier + 4;
                },
                else => return null,
            };
            c.skip(msz) catch return null;
        }
        // A final member may end at an unaligned DHEADER boundary. Its
        // alignment padding belongs to the enclosing serialized payload.
        if (c.pos == out_end) break;
        c.padTo(4) catch return null;
    }
    return reply;
}

fn typeIdRef(id: TypeIdentifierInfo, expected: u8) ?TypeIdRef {
    return switch (id) {
        .hash => |h| if (h.kind == expected) .{ .kind = h.kind, .hash = h.bytes } else null,
        .scc => |h| if (h.kind == expected) .{ .kind = h.kind, .hash = h.bytes, .scc_length = h.length, .scc_index = h.index } else null,
        else => null,
    };
}

/// One node of a parsed TypeIdentifier graph.
pub const TypeIdNode = struct {
    kind: u8 = TK_NONE,
    bound: u32 = 0,
    bounds: [8]u32 = undefined,
    bound_count: u8 = 0,
    element: ?u16 = null,
    key: ?u16 = null,
    hash: [14]u8 = undefined,
    scc_length: i32 = 0,
    scc_index: i32 = 0,
};

pub const StructMemberInfo = struct {
    id: u32,
    flags: u16,
    type_node: u16,
    /// Hash of the member name from the minimal TypeObject. Final types do
    /// not carry member ids on the wire, so assignability compares names.
    name_hash: [4]u8 = .{ 0, 0, 0, 0 },
};

pub const MAX_STRUCT_MEMBERS = 32;

pub const StructInfo = struct {
    flags: u16 = 0,
    members: [MAX_STRUCT_MEMBERS]StructMemberInfo = undefined,
    count: usize = 0,
    nodes: [64]TypeIdNode = undefined,
    node_count: usize = 0,
};

pub fn isPrimitiveKind(kind: u8) bool {
    return switch (kind) {
        TK_BOOLEAN, TK_BYTE, TK_INT8, TK_UINT8, TK_INT16, TK_INT32, TK_INT64, TK_UINT16, TK_UINT32, TK_UINT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128, TK_CHAR8, TK_CHAR16 => true,
        else => false,
    };
}

/// XTypes 1.3 primitive widening: a reader of `reader_kind` is assignable
/// from a writer of `writer_kind` when the value can be represented without
/// loss. Same-kind assignment is always allowed.
pub fn primitiveWidens(reader_kind: u8, writer_kind: u8) bool {
    if (reader_kind == writer_kind) return isPrimitiveKind(reader_kind);
    return switch (writer_kind) {
        TK_BOOLEAN => switch (reader_kind) {
            TK_INT8, TK_UINT8, TK_INT16, TK_UINT16, TK_INT32, TK_UINT32, TK_INT64, TK_UINT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_BYTE => switch (reader_kind) {
            TK_INT8, TK_UINT8, TK_INT16, TK_UINT16, TK_INT32, TK_UINT32, TK_INT64, TK_UINT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128, TK_CHAR8, TK_CHAR16 => true,
            else => false,
        },
        TK_INT8 => switch (reader_kind) {
            TK_INT16, TK_INT32, TK_INT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_UINT8 => switch (reader_kind) {
            TK_INT16, TK_UINT16, TK_INT32, TK_UINT32, TK_INT64, TK_UINT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_INT16 => switch (reader_kind) {
            TK_INT32, TK_INT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_UINT16 => switch (reader_kind) {
            TK_INT32, TK_UINT32, TK_INT64, TK_UINT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_INT32 => switch (reader_kind) {
            TK_INT64, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_UINT32 => switch (reader_kind) {
            TK_INT64, TK_UINT64, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_INT64 => reader_kind == TK_FLOAT128,
        TK_UINT64 => reader_kind == TK_FLOAT128,
        TK_FLOAT32 => switch (reader_kind) {
            TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_FLOAT64 => reader_kind == TK_FLOAT128,
        TK_CHAR8 => switch (reader_kind) {
            TK_CHAR16, TK_INT16, TK_INT32, TK_INT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        TK_CHAR16 => switch (reader_kind) {
            TK_INT32, TK_INT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128 => true,
            else => false,
        },
        else => false,
    };
}

/// True when `info` is a final struct whose members are all primitive and
/// non-optional. This is the subset whose wire layout can be transcoded
/// member-by-member. Keyed members are allowed; `flatPrimitiveCompatible`
/// additionally requires them to keep identical kinds and relative order so
/// the writer-computed KeyHash remains valid.
pub fn flatPrimitiveStruct(info: *const StructInfo) bool {
    const ext_mask: u16 = IS_FINAL | IS_APPENDABLE | IS_MUTABLE;
    if ((info.flags & ext_mask) != IS_FINAL) return false;
    for (info.members[0..info.count]) |member| {
        if ((member.flags & IS_OPTIONAL) != 0) return false;
        if (!isPrimitiveKind(info.nodes[member.type_node].kind)) return false;
    }
    return true;
}

/// True when a reader type with `reader` layout can receive a writer type
/// with `writer` layout by widening primitive members. Key members must keep
/// their kinds and relative order; non-key members may widen.
pub fn flatPrimitiveCompatible(reader: *const StructInfo, writer: *const StructInfo) bool {
    if (!flatPrimitiveStruct(reader) or !flatPrimitiveStruct(writer)) return false;
    if (reader.count != writer.count) return false;

    var reader_key_ids: [MAX_STRUCT_MEMBERS]u32 = undefined;
    var writer_key_ids: [MAX_STRUCT_MEMBERS]u32 = undefined;
    var reader_key_count: usize = 0;
    var writer_key_count: usize = 0;
    for (reader.members[0..reader.count]) |rm| {
        if ((rm.flags & IS_KEY) == 0) continue;
        if (reader_key_count == reader_key_ids.len) return false;
        reader_key_ids[reader_key_count] = rm.id;
        reader_key_count += 1;
    }
    for (writer.members[0..writer.count]) |wm| {
        if ((wm.flags & IS_KEY) == 0) continue;
        if (writer_key_count == writer_key_ids.len) return false;
        writer_key_ids[writer_key_count] = wm.id;
        writer_key_count += 1;
    }
    if (reader_key_count != writer_key_count) return false;
    for (0..reader_key_count) |index| {
        if (reader_key_ids[index] != writer_key_ids[index]) return false;
    }

    for (writer.members[0..writer.count]) |wm| {
        var matched = false;
        for (reader.members[0..reader.count]) |rm| {
            if (rm.id != wm.id) continue;
            matched = true;
            const reader_kind = reader.nodes[rm.type_node].kind;
            const writer_kind = writer.nodes[wm.type_node].kind;
            if ((rm.flags & IS_KEY) != (wm.flags & IS_KEY)) return false;
            if ((rm.flags & IS_KEY) != 0 and reader_kind != writer_kind) return false;
            if (!primitiveWidens(reader_kind, writer_kind)) return false;
            break;
        }
        if (!matched) return false;
    }
    return true;
}

/// Upper bound on a coerced array's element count. Larger arrays stay on the
/// strict type-id path instead of allocating a per-sample conversion buffer.
pub const MAX_COERCION_ELEMENTS: usize = 1 << 20;

pub fn arrayElementCount(node: TypeIdNode) ?usize {
    if (node.bound_count == 0) return null;
    var total: usize = 1;
    var index: usize = 0;
    while (index < node.bound_count) : (index += 1) {
        total = std.math.mul(usize, total, node.bounds[index]) catch return null;
        if (total > MAX_COERCION_ELEMENTS) return null;
    }
    return total;
}

fn primitiveNode(node: TypeIdNode) ?u8 {
    if (!isPrimitiveKind(node.kind)) return null;
    return node.kind;
}

fn collectionNodeCompatible(reader: *const StructInfo, rnode: TypeIdNode, writer: *const StructInfo, wnode: TypeIdNode) bool {
    if (isSequenceKind(rnode.kind) or isSequenceKind(wnode.kind)) {
        if (!(isSequenceKind(rnode.kind) and isSequenceKind(wnode.kind))) return false;
        if (!boundAssignable(rnode.bound, wnode.bound)) return false;
        const re = reader.nodes[rnode.element orelse return false];
        const we = writer.nodes[wnode.element orelse return false];
        const rk = primitiveNode(re) orelse return false;
        const wk = primitiveNode(we) orelse return false;
        return primitiveWidens(rk, wk);
    }
    if (isArrayKind(rnode.kind) or isArrayKind(wnode.kind)) {
        if (!(isArrayKind(rnode.kind) and isArrayKind(wnode.kind))) return false;
        if (rnode.bound_count != wnode.bound_count) return false;
        var index: usize = 0;
        while (index < rnode.bound_count) : (index += 1) {
            if (rnode.bounds[index] != wnode.bounds[index]) return false;
        }
        if (arrayElementCount(rnode) == null) return false;
        const re = reader.nodes[rnode.element orelse return false];
        const we = writer.nodes[wnode.element orelse return false];
        const rk = primitiveNode(re) orelse return false;
        const wk = primitiveNode(we) orelse return false;
        return primitiveWidens(rk, wk);
    }
    if (isMapKind(rnode.kind) or isMapKind(wnode.kind)) {
        if (!(isMapKind(rnode.kind) and isMapKind(wnode.kind))) return false;
        if (!boundAssignable(rnode.bound, wnode.bound)) return false;
        const rkey = reader.nodes[rnode.key orelse return false];
        const wkey = writer.nodes[wnode.key orelse return false];
        const rvalue = reader.nodes[rnode.element orelse return false];
        const wvalue = writer.nodes[wnode.element orelse return false];
        const rk = primitiveNode(rkey) orelse return false;
        const wk = primitiveNode(wkey) orelse return false;
        const rv = primitiveNode(rvalue) orelse return false;
        const wv = primitiveNode(wvalue) orelse return false;
        return primitiveWidens(rk, wk) and primitiveWidens(rv, wv);
    }
    return false;
}

fn collectionNodeIdentical(reader: *const StructInfo, rnode: TypeIdNode, writer: *const StructInfo, wnode: TypeIdNode) bool {
    if (isSequenceKind(rnode.kind) or isSequenceKind(wnode.kind)) {
        if (!(isSequenceKind(rnode.kind) and isSequenceKind(wnode.kind))) return false;
        if (rnode.bound != wnode.bound) return false;
        const re = reader.nodes[rnode.element orelse return false];
        const we = writer.nodes[wnode.element orelse return false];
        return re.kind == we.kind;
    }
    if (isArrayKind(rnode.kind) or isArrayKind(wnode.kind)) {
        if (!(isArrayKind(rnode.kind) and isArrayKind(wnode.kind))) return false;
        if (rnode.bound_count != wnode.bound_count) return false;
        var index: usize = 0;
        while (index < rnode.bound_count) : (index += 1) {
            if (rnode.bounds[index] != wnode.bounds[index]) return false;
        }
        const re = reader.nodes[rnode.element orelse return false];
        const we = writer.nodes[wnode.element orelse return false];
        return re.kind == we.kind;
    }
    if (isMapKind(rnode.kind) or isMapKind(wnode.kind)) {
        if (!(isMapKind(rnode.kind) and isMapKind(wnode.kind))) return false;
        if (rnode.bound != wnode.bound) return false;
        const rkey = reader.nodes[rnode.key orelse return false];
        const wkey = writer.nodes[wnode.key orelse return false];
        const rvalue = reader.nodes[rnode.element orelse return false];
        const wvalue = writer.nodes[wnode.element orelse return false];
        return rkey.kind == wkey.kind and rvalue.kind == wvalue.kind;
    }
    return false;
}

/// True when `info` is a final struct whose members are primitive or
/// primitive collections (sequence, array or map). This is the v2 coercion
/// subset; nested collections, strings, enums, unions and nested structs stay
/// on the strict path.
fn primitiveCollectionMember(info: *const StructInfo, node: TypeIdNode) bool {
    if (isSequenceKind(node.kind)) {
        const element = info.nodes[node.element orelse return false];
        return isPrimitiveKind(element.kind);
    }
    if (isArrayKind(node.kind)) {
        const element = info.nodes[node.element orelse return false];
        return isPrimitiveKind(element.kind) and arrayElementCount(node) != null;
    }
    if (isMapKind(node.kind)) {
        const key = info.nodes[node.key orelse return false];
        const value = info.nodes[node.element orelse return false];
        return isPrimitiveKind(key.kind) and isPrimitiveKind(value.kind);
    }
    return false;
}

pub fn coercibleStruct(info: *const StructInfo) bool {
    const ext_mask: u16 = IS_FINAL | IS_APPENDABLE | IS_MUTABLE;
    if ((info.flags & ext_mask) != IS_FINAL) return false;
    for (info.members[0..info.count]) |member| {
        if ((member.flags & IS_OPTIONAL) != 0) return false;
        const node = info.nodes[member.type_node];
        if (isPrimitiveKind(node.kind)) continue;
        if (!primitiveCollectionMember(info, node)) return false;
    }
    return true;
}

/// True when a reader type with `reader` layout can receive a writer type
/// with `writer` layout by widening primitives or primitive collection
/// elements. Key members must remain identical (including collection bounds).
pub fn coercibleCompatible(reader: *const StructInfo, writer: *const StructInfo) bool {
    if (!coercibleStruct(reader) or !coercibleStruct(writer)) return false;
    if (reader.count != writer.count) return false;

    var reader_key_ids: [MAX_STRUCT_MEMBERS]u32 = undefined;
    var writer_key_ids: [MAX_STRUCT_MEMBERS]u32 = undefined;
    var reader_key_count: usize = 0;
    var writer_key_count: usize = 0;
    for (reader.members[0..reader.count]) |rm| {
        if ((rm.flags & IS_KEY) == 0) continue;
        if (reader_key_count == reader_key_ids.len) return false;
        reader_key_ids[reader_key_count] = rm.id;
        reader_key_count += 1;
    }
    for (writer.members[0..writer.count]) |wm| {
        if ((wm.flags & IS_KEY) == 0) continue;
        if (writer_key_count == writer_key_ids.len) return false;
        writer_key_ids[writer_key_count] = wm.id;
        writer_key_count += 1;
    }
    if (reader_key_count != writer_key_count) return false;
    for (0..reader_key_count) |index| {
        if (reader_key_ids[index] != writer_key_ids[index]) return false;
    }

    for (writer.members[0..writer.count]) |wm| {
        var matched = false;
        for (reader.members[0..reader.count]) |rm| {
            if (rm.id != wm.id) continue;
            matched = true;
            if ((rm.flags & IS_KEY) != (wm.flags & IS_KEY)) return false;
            const rnode = reader.nodes[rm.type_node];
            const wnode = writer.nodes[wm.type_node];
            if ((rm.flags & IS_KEY) != 0) {
                if (isPrimitiveKind(rnode.kind) or isPrimitiveKind(wnode.kind)) {
                    if (rnode.kind != wnode.kind) return false;
                } else if (!collectionNodeIdentical(reader, rnode, writer, wnode)) {
                    return false;
                }
            } else if (isPrimitiveKind(rnode.kind) or isPrimitiveKind(wnode.kind)) {
                if (!isPrimitiveKind(rnode.kind) or !isPrimitiveKind(wnode.kind)) return false;
                if (!primitiveWidens(rnode.kind, wnode.kind)) return false;
            } else if (!collectionNodeCompatible(reader, rnode, writer, wnode)) {
                return false;
            }
            break;
        }
        if (!matched) return false;
    }
    return true;
}

pub const MAX_NESTED_COERCION_DEPTH: usize = 8;

fn isHashNode(node: TypeIdNode) bool {
    return node.kind == EK_MINIMAL or node.kind == EK_COMPLETE or
        node.kind == TI_STRONGLY_CONNECTED_COMPONENT;
}

fn resolveHashNode(resolver: ?TypeObjectResolver, node: TypeIdNode) ?[]const u8 {
    const res = resolver orelse return null;
    return res.lookup(res.ctx, node.hash, node.scc_length, node.scc_index);
}

pub fn isHashTypeNode(node: TypeIdNode) bool {
    return isHashNode(node);
}

/// Resolve a hash/SCC member reference to a nested final struct, or null when
/// the referenced TypeObject is missing or not a struct.
pub fn resolveNestedStruct(resolver: ?TypeObjectResolver, node: TypeIdNode) ?StructInfo {
    const object = resolveHashNode(resolver, node) orelse return null;
    if (minimalTypeKind(object) != TK_STRUCTURE) return null;
    return parseMinimalStruct(object);
}

/// Resolve a hash/SCC member reference to an enum TypeObject, or null when the
/// referenced TypeObject is missing or not an enum.
pub fn resolveEnum(resolver: ?TypeObjectResolver, node: TypeIdNode) ?ParsedEnum {
    const object = resolveHashNode(resolver, node) orelse return null;
    if (minimalTypeKind(object) != TK_ENUM) return null;
    return parseMinimalEnum(object);
}

/// True when `info` is a final struct whose members are primitives, primitive
/// collections or nested final structs of the same subset. `allow_strings`
/// additionally permits string8/string16 members.
fn coercibleStructInner(
    info: *const StructInfo,
    resolver: ?TypeObjectResolver,
    depth: usize,
    allow_strings: bool,
    allow_enums: bool,
) bool {
    if (depth > MAX_NESTED_COERCION_DEPTH) return false;
    const ext_mask: u16 = IS_FINAL | IS_APPENDABLE | IS_MUTABLE;
    if ((info.flags & ext_mask) != IS_FINAL) return false;
    for (info.members[0..info.count]) |member| {
        if ((member.flags & IS_OPTIONAL) != 0) return false;
        const node = info.nodes[member.type_node];
        if (isPrimitiveKind(node.kind)) continue;
        if (primitiveCollectionMember(info, node)) continue;
        if (allow_strings and isStringKind(node.kind)) continue;
        if (!isHashNode(node)) return false;
        const object = resolveHashNode(resolver, node) orelse return false;
        const kind = minimalTypeKind(object) orelse return false;
        if (kind == TK_STRUCTURE) {
            const nested = parseMinimalStruct(object) orelse return false;
            if (!coercibleStructInner(&nested, resolver, depth + 1, allow_strings, allow_enums)) return false;
            continue;
        }
        if (allow_enums and kind == TK_ENUM) continue;
        return false;
    }
    return true;
}

pub fn nestedCoercibleStruct(
    info: *const StructInfo,
    resolver: ?TypeObjectResolver,
    depth: usize,
) bool {
    return coercibleStructInner(info, resolver, depth, false, false);
}

pub fn stringCoercibleStruct(
    info: *const StructInfo,
    resolver: ?TypeObjectResolver,
    depth: usize,
) bool {
    return coercibleStructInner(info, resolver, depth, true, false);
}

pub fn enumCoercibleStruct(
    info: *const StructInfo,
    resolver: ?TypeObjectResolver,
    depth: usize,
) bool {
    return coercibleStructInner(info, resolver, depth, true, true);
}

fn nodeIdenticalInner(
    reader: *const StructInfo,
    rnode: TypeIdNode,
    writer: *const StructInfo,
    wnode: TypeIdNode,
    allow_strings: bool,
) bool {
    if (isPrimitiveKind(rnode.kind) or isPrimitiveKind(wnode.kind)) {
        return isPrimitiveKind(rnode.kind) and isPrimitiveKind(wnode.kind) and
            rnode.kind == wnode.kind;
    }
    if (isSequenceKind(rnode.kind) or isSequenceKind(wnode.kind) or
        isArrayKind(rnode.kind) or isArrayKind(wnode.kind) or
        isMapKind(rnode.kind) or isMapKind(wnode.kind))
    {
        return collectionNodeIdentical(reader, rnode, writer, wnode);
    }
    if (isStringKind(rnode.kind) or isStringKind(wnode.kind)) {
        if (!allow_strings) return false;
        if (!isStringKind(rnode.kind) or !isStringKind(wnode.kind)) return false;
        if (isString16Kind(rnode.kind) != isString16Kind(wnode.kind)) return false;
        return rnode.bound == wnode.bound;
    }
    if (isHashNode(rnode) and isHashNode(wnode)) {
        return std.mem.eql(u8, &rnode.hash, &wnode.hash) and
            rnode.scc_length == wnode.scc_length and
            rnode.scc_index == wnode.scc_index;
    }
    return false;
}

fn nodeCompatibleInner(
    reader: *const StructInfo,
    rnode: TypeIdNode,
    writer: *const StructInfo,
    wnode: TypeIdNode,
    resolver: ?TypeObjectResolver,
    depth: usize,
    allow_strings: bool,
    allow_enums: bool,
) bool {
    if (isPrimitiveKind(rnode.kind) or isPrimitiveKind(wnode.kind)) {
        return isPrimitiveKind(rnode.kind) and isPrimitiveKind(wnode.kind) and
            primitiveWidens(rnode.kind, wnode.kind);
    }
    if (isSequenceKind(rnode.kind) or isSequenceKind(wnode.kind) or
        isArrayKind(rnode.kind) or isArrayKind(wnode.kind) or
        isMapKind(rnode.kind) or isMapKind(wnode.kind))
    {
        return collectionNodeCompatible(reader, rnode, writer, wnode);
    }
    if (isStringKind(rnode.kind) or isStringKind(wnode.kind)) {
        if (!allow_strings) return false;
        if (!isStringKind(rnode.kind) or !isStringKind(wnode.kind)) return false;
        if (isString16Kind(rnode.kind) != isString16Kind(wnode.kind)) return false;
        return boundAssignable(rnode.bound, wnode.bound);
    }
    if (!isHashNode(rnode) or !isHashNode(wnode)) return false;
    const reader_object = resolveHashNode(resolver, rnode) orelse return false;
    const writer_object = resolveHashNode(resolver, wnode) orelse return false;
    const reader_kind = minimalTypeKind(reader_object) orelse return false;
    const writer_kind = minimalTypeKind(writer_object) orelse return false;
    if (reader_kind == TK_STRUCTURE and writer_kind == TK_STRUCTURE) {
        const reader_nested = parseMinimalStruct(reader_object) orelse return false;
        const writer_nested = parseMinimalStruct(writer_object) orelse return false;
        return coercibleCompatibleInner(&reader_nested, &writer_nested, resolver, depth + 1, allow_strings, allow_enums);
    }
    if (allow_enums and reader_kind == TK_ENUM and writer_kind == TK_ENUM) {
        return std.mem.eql(u8, &rnode.hash, &wnode.hash) and
            rnode.scc_length == wnode.scc_length and
            rnode.scc_index == wnode.scc_index;
    }
    return false;
}

fn coercibleCompatibleInner(
    reader: *const StructInfo,
    writer: *const StructInfo,
    resolver: ?TypeObjectResolver,
    depth: usize,
    allow_strings: bool,
    allow_enums: bool,
) bool {
    if (depth > MAX_NESTED_COERCION_DEPTH) return false;
    if (!coercibleStructInner(reader, resolver, depth, allow_strings, allow_enums)) return false;
    if (!coercibleStructInner(writer, resolver, depth, allow_strings, allow_enums)) return false;
    if (reader.count != writer.count) return false;

    var reader_key_ids: [MAX_STRUCT_MEMBERS]u32 = undefined;
    var writer_key_ids: [MAX_STRUCT_MEMBERS]u32 = undefined;
    var reader_key_count: usize = 0;
    var writer_key_count: usize = 0;
    for (reader.members[0..reader.count]) |rm| {
        if ((rm.flags & IS_KEY) == 0) continue;
        if (reader_key_count == reader_key_ids.len) return false;
        reader_key_ids[reader_key_count] = rm.id;
        reader_key_count += 1;
    }
    for (writer.members[0..writer.count]) |wm| {
        if ((wm.flags & IS_KEY) == 0) continue;
        if (writer_key_count == writer_key_ids.len) return false;
        writer_key_ids[writer_key_count] = wm.id;
        writer_key_count += 1;
    }
    if (reader_key_count != writer_key_count) return false;
    for (0..reader_key_count) |index| {
        if (reader_key_ids[index] != writer_key_ids[index]) return false;
    }

    for (writer.members[0..writer.count]) |wm| {
        var matched = false;
        for (reader.members[0..reader.count]) |rm| {
            if (rm.id != wm.id) continue;
            matched = true;
            if ((rm.flags & IS_KEY) != (wm.flags & IS_KEY)) return false;
            const rnode = reader.nodes[rm.type_node];
            const wnode = writer.nodes[wm.type_node];
            if ((rm.flags & IS_KEY) != 0) {
                if (!nodeIdenticalInner(reader, rnode, writer, wnode, allow_strings)) return false;
            } else if (!nodeCompatibleInner(reader, rnode, writer, wnode, resolver, depth, allow_strings, allow_enums)) {
                return false;
            }
            break;
        }
        if (!matched) return false;
    }
    return true;
}

/// True when a reader type with `reader` layout can receive a writer type
/// with `writer` layout by widening primitives, primitive collection elements
/// or nested final structs. Key members must remain identical.
pub fn nestedCoercibleCompatible(
    reader: *const StructInfo,
    writer: *const StructInfo,
    resolver: ?TypeObjectResolver,
    depth: usize,
) bool {
    return coercibleCompatibleInner(reader, writer, resolver, depth, false, false);
}

/// Like `nestedCoercibleCompatible`, with identical-or-bound-compatible
/// string8/string16 members included.
pub fn stringCoercibleCompatible(
    reader: *const StructInfo,
    writer: *const StructInfo,
    resolver: ?TypeObjectResolver,
    depth: usize,
) bool {
    return coercibleCompatibleInner(reader, writer, resolver, depth, true, false);
}

/// Like `stringCoercibleCompatible`, with identical enum members included.
pub fn enumCoercibleCompatible(
    reader: *const StructInfo,
    writer: *const StructInfo,
    resolver: ?TypeObjectResolver,
    depth: usize,
) bool {
    return coercibleCompatibleInner(reader, writer, resolver, depth, true, true);
}

fn isString8Kind(kind: u8) bool {
    return kind == TI_STRING8_SMALL or kind == TI_STRING8_LARGE;
}

pub fn isString16Kind(kind: u8) bool {
    return kind == TI_STRING16_SMALL or kind == TI_STRING16_LARGE;
}

pub fn isStringKind(kind: u8) bool {
    return isString8Kind(kind) or isString16Kind(kind);
}

pub fn isSequenceKind(kind: u8) bool {
    return kind == TI_PLAIN_SEQUENCE_SMALL or kind == TI_PLAIN_SEQUENCE_LARGE;
}

pub fn isArrayKind(kind: u8) bool {
    return kind == TI_PLAIN_ARRAY_SMALL or kind == TI_PLAIN_ARRAY_LARGE;
}

pub fn isMapKind(kind: u8) bool {
    return kind == TI_PLAIN_MAP_SMALL or kind == TI_PLAIN_MAP_LARGE;
}

fn parseTypeIdNodeInto(c: *Cursor, nodes: []TypeIdNode, count: *usize, depth: usize) !u16 {
    if (count.* >= nodes.len or depth > 8) return error.InvalidTypeObject;
    const index: u16 = @intCast(count.*);
    count.* += 1;
    var node = TypeIdNode{};
    const kind = try c.readU8();
    node.kind = kind;
    switch (kind) {
        TK_NONE => {},
        TK_BOOLEAN, TK_BYTE, TK_INT8, TK_UINT8, TK_INT16, TK_INT32, TK_INT64, TK_UINT16, TK_UINT32, TK_UINT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128, TK_CHAR8, TK_CHAR16 => {},
        EK_MINIMAL, EK_COMPLETE => {
            const hash = try c.readBytes(14);
            @memcpy(&node.hash, hash);
        },
        TI_STRING8_SMALL, TI_STRING16_SMALL => node.bound = try c.readU8(),
        TI_STRING8_LARGE, TI_STRING16_LARGE => node.bound = try c.readU32(),
        TI_PLAIN_SEQUENCE_SMALL, TI_PLAIN_SEQUENCE_LARGE => {
            _ = try c.readU8(); // PlainCollectionHeader.equiv_kind
            _ = try c.readU16(); // element_flags
            node.bound = if (kind == TI_PLAIN_SEQUENCE_SMALL) try c.readU8() else try c.readU32();
            node.element = try parseTypeIdNodeInto(c, nodes, count, depth + 1);
        },
        TI_PLAIN_MAP_SMALL, TI_PLAIN_MAP_LARGE => {
            _ = try c.readU8(); // PlainCollectionHeader.equiv_kind
            _ = try c.readU16(); // element_flags
            node.bound = if (kind == TI_PLAIN_MAP_SMALL) try c.readU8() else try c.readU32();
            node.element = try parseTypeIdNodeInto(c, nodes, count, depth + 1);
            _ = try c.readU16(); // key_flags
            node.key = try parseTypeIdNodeInto(c, nodes, count, depth + 1);
        },
        TI_PLAIN_ARRAY_SMALL, TI_PLAIN_ARRAY_LARGE => {
            _ = try c.readU8();
            _ = try c.readU16();
            const dims = try c.readU32();
            if (dims > node.bounds.len) return error.InvalidTypeObject;
            var di: u32 = 0;
            while (di < dims) : (di += 1) {
                node.bounds[di] = if (kind == TI_PLAIN_ARRAY_SMALL) try c.readU8() else try c.readU32();
            }
            node.bound_count = @intCast(dims);
            node.element = try parseTypeIdNodeInto(c, nodes, count, depth + 1);
        },
        TI_STRONGLY_CONNECTED_COMPONENT => {
            const id = try readSccRef(c);
            node.hash = id.hash;
            node.scc_length = id.scc_length;
            node.scc_index = id.scc_index;
        },
        else => return error.InvalidTypeObject,
    }
    nodes[index] = node;
    return index;
}

fn parseTypeIdNode(c: *Cursor, info: *StructInfo, depth: usize) !u16 {
    return parseTypeIdNodeInto(c, info.nodes[0..], &info.node_count, depth);
}

/// Parse a serialized minimal TypeObject for a struct.
pub fn parseMinimalStruct(object: []const u8) ?StructInfo {
    var info = StructInfo{};
    var c = Cursor{ .data = object };
    const object_len = c.readU32() catch return null;
    if (object_len > c.data.len) return null;
    if ((c.readU8() catch return null) != EK_MINIMAL) return null;
    if ((c.readU8() catch return null) != TK_STRUCTURE) return null;
    info.flags = c.readU16() catch return null;
    _ = c.readU32() catch return null; // MinimalStructHeader DHEADER
    const base = parseTypeIdNode(&c, &info, 0) catch return null;
    if (info.nodes[base].kind != TK_NONE) return null;
    c.padTo(4) catch return null;
    _ = c.readU32() catch return null; // member_seq DHEADER
    const count = c.readU32() catch return null;
    if (count > info.members.len) return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        c.padTo(4) catch return null;
        _ = c.readU32() catch return null; // member DHEADER
        const id = c.readU32() catch return null;
        const flags = c.readU16() catch return null;
        const type_node = parseTypeIdNode(&c, &info, 0) catch return null;
        const name_hash = (c.readBytes(4) catch return null)[0..4].*;
        info.members[info.count] = .{
            .id = id,
            .flags = flags,
            .type_node = type_node,
            .name_hash = name_hash,
        };
        info.count += 1;
    }
    return info;
}

pub const ParsedBitfield = struct {
    position: u16,
    flags: u16,
    bits: u8,
    holder: u8,
    name_hash: [4]u8,
};

pub const ParsedBitset = struct {
    fields: [64]ParsedBitfield = undefined,
    count: usize = 0,
};

/// Parse a serialized minimal TypeObject for a bitset.
pub fn parseMinimalBitset(object: []const u8) ?ParsedBitset {
    var info = ParsedBitset{};
    var c = Cursor{ .data = object };
    const object_len = c.readU32() catch return null;
    if (object_len > c.data.len) return null;
    if ((c.readU8() catch return null) != EK_MINIMAL) return null;
    if ((c.readU8() catch return null) != TK_BITSET) return null;
    c.padTo(4) catch return null;
    const type_len = c.readU32() catch return null;
    const type_end = c.pos + type_len;
    if (type_end > c.data.len) return null;
    _ = c.readU16() catch return null; // bitset_flags
    c.padTo(4) catch return null;
    const header_len = c.readU32() catch return null;
    c.pos += header_len; // MinimalBitsetHeader is empty
    if (c.pos > type_end) return null;
    c.padTo(4) catch return null;
    const seq_len = c.readU32() catch return null;
    const seq_end = c.pos + seq_len;
    if (seq_end > type_end) return null;
    const count = c.readU32() catch return null;
    if (count > info.fields.len) return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        c.padTo(4) catch return null;
        const field_len = c.readU32() catch return null;
        const field_end = c.pos + field_len;
        if (field_end > seq_end) return null;
        const position = c.readU16() catch return null;
        const flags = c.readU16() catch return null;
        const bits = c.readU8() catch return null;
        const holder = c.readU8() catch return null;
        const name_hash = (c.readBytes(4) catch return null)[0..4].*;
        info.fields[info.count] = .{
            .position = position,
            .flags = flags,
            .bits = bits,
            .holder = holder,
            .name_hash = name_hash,
        };
        info.count += 1;
        c.pos = field_end;
    }
    return info;
}

/// XTypes bitset assignability. The common field prefix must agree on
/// position, width, holder type and (unless member names are ignored) name.
/// A reader may ignore trailing writer fields, but it cannot expect fields the
/// writer does not send. `prevent_type_widening` requires the field sets to
/// match exactly.
pub fn bitsetAssignableWithOptions(
    reader: *const ParsedBitset,
    writer: *const ParsedBitset,
    options: AssignabilityOptions,
) bool {
    if (reader.count > writer.count) return false;
    if (options.prevent_type_widening and reader.count != writer.count) return false;
    var i: usize = 0;
    while (i < reader.count) : (i += 1) {
        const r = reader.fields[i];
        const w = writer.fields[i];
        if (r.position != w.position or r.bits != w.bits or r.holder != w.holder) return false;
        if (!options.ignore_member_names and !std.mem.eql(u8, &r.name_hash, &w.name_hash)) return false;
    }
    return true;
}

pub fn bitsetAssignable(reader: *const ParsedBitset, writer: *const ParsedBitset) bool {
    return bitsetAssignableWithOptions(reader, writer, .{});
}

pub const ParsedEnumLiteral = struct {
    value: i32,
    flags: u16,
    name_hash: [4]u8,
};

pub const ParsedEnum = struct {
    flags: u16 = 0,
    bit_bound: u16 = 0,
    literals: [64]ParsedEnumLiteral = undefined,
    count: usize = 0,
};

/// Parse a serialized minimal TypeObject for an enumerated type.
pub fn parseMinimalEnum(object: []const u8) ?ParsedEnum {
    var info = ParsedEnum{};
    var c = Cursor{ .data = object };
    const object_len = c.readU32() catch return null;
    if (object_len > c.data.len) return null;
    if ((c.readU8() catch return null) != EK_MINIMAL) return null;
    if ((c.readU8() catch return null) != TK_ENUM) return null;
    info.flags = c.readU16() catch return null;
    const header_len = c.readU32() catch return null;
    const header_end = c.pos + header_len;
    info.bit_bound = c.readU16() catch return null;
    c.pos = header_end;
    c.padTo(4) catch return null;
    const seq_len = c.readU32() catch return null;
    const seq_end = c.pos + seq_len;
    if (seq_end > c.data.len) return null;
    const count = c.readU32() catch return null;
    if (count > info.literals.len) return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        c.padTo(4) catch return null;
        const literal_len = c.readU32() catch return null;
        const literal_end = c.pos + literal_len;
        const common_len = c.readU32() catch return null;
        const common_end = c.pos + common_len;
        const value: i32 = @bitCast(c.readU32() catch return null);
        const flags = c.readU16() catch return null;
        c.pos = common_end;
        if (c.pos > literal_end) return null;
        const name_hash = (c.readBytes(4) catch return null)[0..4].*;
        info.literals[info.count] = .{ .value = value, .flags = flags, .name_hash = name_hash };
        info.count += 1;
        c.pos = literal_end;
    }
    return info;
}

/// XTypes enum assignability. The wire width (bit bound) must match. Final
/// enums require the same literals; appendable/mutable enums may add literals
/// as long as every shared value keeps its name.
pub fn enumAssignableWithOptions(
    reader: *const ParsedEnum,
    writer: *const ParsedEnum,
    options: AssignabilityOptions,
) bool {
    if (reader.bit_bound != writer.bit_bound) return false;
    const ext_mask: u16 = IS_FINAL | IS_APPENDABLE | IS_MUTABLE;
    // XTypes 1.2 declares enum_flags unused; FastDDS emits zero. Treat
    // that representation as final while retaining XTypes 1.3 extensions.
    const r_flags = reader.flags & ext_mask;
    const w_flags = writer.flags & ext_mask;
    const r_ext = if (r_flags == 0) IS_FINAL else r_flags;
    const w_ext = if (w_flags == 0) IS_FINAL else w_flags;
    if (r_ext != w_ext) return false;
    if (r_ext == IS_FINAL) {
        if (reader.count != writer.count) return false;
        var i: usize = 0;
        while (i < reader.count) : (i += 1) {
            if (reader.literals[i].value != writer.literals[i].value) return false;
            if (!options.ignore_member_names and
                !std.mem.eql(u8, &reader.literals[i].name_hash, &writer.literals[i].name_hash)) return false;
        }
        return true;
    }
    // Literals are ordered by increasing value. Extra literals on either side
    // are ignored; shared values must agree on the name.
    var ri: usize = 0;
    var wi: usize = 0;
    while (ri < reader.count and wi < writer.count) {
        const rv = reader.literals[ri].value;
        const wv = writer.literals[wi].value;
        if (rv == wv) {
            if (!options.ignore_member_names and
                !std.mem.eql(u8, &reader.literals[ri].name_hash, &writer.literals[wi].name_hash)) return false;
            ri += 1;
            wi += 1;
        } else if (rv < wv) {
            ri += 1;
        } else {
            wi += 1;
        }
    }
    return true;
}

pub const ParsedBitflag = struct {
    position: u16,
    flags: u16,
    name_hash: [4]u8,
};

pub const ParsedBitmask = struct {
    flags: u16 = 0,
    bit_bound: u16 = 0,
    flag_seq: [64]ParsedBitflag = undefined,
    count: usize = 0,
};

/// Parse a serialized minimal TypeObject for a bitmask.
pub fn parseMinimalBitmask(object: []const u8) ?ParsedBitmask {
    var info = ParsedBitmask{};
    var c = Cursor{ .data = object };
    const object_len = c.readU32() catch return null;
    if (object_len > c.data.len) return null;
    if ((c.readU8() catch return null) != EK_MINIMAL) return null;
    if ((c.readU8() catch return null) != TK_BITMASK) return null;
    c.padTo(4) catch return null;
    const type_len = c.readU32() catch return null;
    const type_end = c.pos + type_len;
    if (type_end > c.data.len) return null;
    info.flags = c.readU16() catch return null;
    c.padTo(4) catch return null;
    const header_len = c.readU32() catch return null;
    const header_end = c.pos + header_len;
    info.bit_bound = c.readU16() catch return null;
    c.pos = header_end;
    c.padTo(4) catch return null;
    const seq_len = c.readU32() catch return null;
    const seq_end = c.pos + seq_len;
    if (seq_end > type_end) return null;
    const count = c.readU32() catch return null;
    if (count > info.flag_seq.len) return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        c.padTo(4) catch return null;
        const flag_len = c.readU32() catch return null;
        const flag_end = c.pos + flag_len;
        if (flag_end > seq_end) return null;
        const position = c.readU16() catch return null;
        const flags = c.readU16() catch return null;
        const name_hash = (c.readBytes(4) catch return null)[0..4].*;
        info.flag_seq[info.count] = .{ .position = position, .flags = flags, .name_hash = name_hash };
        info.count += 1;
        c.pos = flag_end;
    }
    return info;
}

/// XTypes bitmask assignability. The bit bound determines the wire width and
/// must match. Shared flag positions must agree; `prevent_type_widening`
/// requires the same flag set.
pub fn bitmaskAssignableWithOptions(
    reader: *const ParsedBitmask,
    writer: *const ParsedBitmask,
    options: AssignabilityOptions,
) bool {
    if (reader.bit_bound != writer.bit_bound) return false;
    if (options.prevent_type_widening and reader.count != writer.count) return false;
    const common = @min(reader.count, writer.count);
    var i: usize = 0;
    while (i < common) : (i += 1) {
        if (reader.flag_seq[i].position != writer.flag_seq[i].position) return false;
        if (!options.ignore_member_names and
            !std.mem.eql(u8, &reader.flag_seq[i].name_hash, &writer.flag_seq[i].name_hash)) return false;
    }
    return true;
}

pub const ParsedUnionMember = struct {
    id: u32,
    flags: u16,
    type_node: u16,
    labels: [16]i32 = undefined,
    label_count: usize = 0,
    name_hash: [4]u8,
};

pub const ParsedUnion = struct {
    flags: u16 = 0,
    disc_flags: u16 = 0,
    disc_node: u16 = 0,
    members: [32]ParsedUnionMember = undefined,
    count: usize = 0,
    nodes: [64]TypeIdNode = undefined,
    node_count: usize = 0,
};

/// Parse a serialized minimal TypeObject for a tagged union.
pub fn parseMinimalUnion(object: []const u8) ?ParsedUnion {
    var info = ParsedUnion{};
    var c = Cursor{ .data = object };
    const object_len = c.readU32() catch return null;
    if (object_len > c.data.len) return null;
    if ((c.readU8() catch return null) != EK_MINIMAL) return null;
    if ((c.readU8() catch return null) != TK_UNION) return null;
    info.flags = c.readU16() catch return null;
    const header_len = c.readU32() catch return null;
    c.pos += header_len;
    if (c.pos > c.data.len) return null;
    const disc_len = c.readU32() catch return null;
    const disc_end = c.pos + disc_len;
    info.disc_flags = c.readU16() catch return null;
    info.disc_node = parseTypeIdNodeInto(&c, info.nodes[0..], &info.node_count, 0) catch return null;
    c.pos = disc_end;
    c.padTo(4) catch return null;
    const seq_len = c.readU32() catch return null;
    const seq_end = c.pos + seq_len;
    if (seq_end > c.data.len) return null;
    const count = c.readU32() catch return null;
    if (count > info.members.len) return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        c.padTo(4) catch return null;
        const member_len = c.readU32() catch return null;
        const member_end = c.pos + member_len;
        if (member_end > seq_end) return null;
        var member = ParsedUnionMember{
            .id = c.readU32() catch return null,
            .flags = c.readU16() catch return null,
            .type_node = 0,
            .name_hash = undefined,
        };
        member.type_node = parseTypeIdNodeInto(&c, info.nodes[0..], &info.node_count, 0) catch return null;
        c.padTo(4) catch return null;
        const label_count = c.readU32() catch return null;
        if (label_count > member.labels.len) return null;
        var li: u32 = 0;
        while (li < label_count) : (li += 1) {
            member.labels[li] = @bitCast(c.readU32() catch return null);
        }
        member.label_count = label_count;
        member.name_hash = (c.readBytes(4) catch return null)[0..4].*;
        info.members[info.count] = member;
        info.count += 1;
        c.pos = member_end;
    }
    return info;
}

/// XTypes union assignability: matching extensibility, assignable
/// discriminators, matching key flags, assignable member types and, for final
/// unions or strict widening, identical case labels. A writer member that the
/// reader does not know is only acceptable when the reader has a default
/// member to absorb it.
const SccPair = struct {
    reader_hash: [14]u8,
    reader_length: i32,
    reader_index: i32,
    writer_hash: [14]u8,
    writer_length: i32,
    writer_index: i32,
};

/// Coinductive hypothesis set for recursive type assignability. Revisiting a
/// pair of SCC members assumes they are assignable, which terminates cycles.
pub const AssignabilityContext = struct {
    pairs: [256]SccPair = undefined,
    count: usize = 0,

    fn contains(self: *const AssignabilityContext, pair: SccPair) bool {
        for (self.pairs[0..self.count]) |existing| {
            if (std.mem.eql(u8, &existing.reader_hash, &pair.reader_hash) and
                existing.reader_length == pair.reader_length and
                existing.reader_index == pair.reader_index and
                std.mem.eql(u8, &existing.writer_hash, &pair.writer_hash) and
                existing.writer_length == pair.writer_length and
                existing.writer_index == pair.writer_index)
            {
                return true;
            }
        }
        return false;
    }

    fn add(self: *AssignabilityContext, pair: SccPair) void {
        if (self.count == self.pairs.len) return;
        self.pairs[self.count] = pair;
        self.count += 1;
    }
};

pub fn unionAssignableWithResolver(
    reader: *const ParsedUnion,
    writer: *const ParsedUnion,
    options: AssignabilityOptions,
    resolver: ?TypeObjectResolver,
    depth: usize,
) bool {
    var context = AssignabilityContext{};
    return unionAssignableWithResolverCtx(reader, writer, options, resolver, depth, &context);
}

fn unionAssignableWithResolverCtx(
    reader: *const ParsedUnion,
    writer: *const ParsedUnion,
    options: AssignabilityOptions,
    resolver: ?TypeObjectResolver,
    depth: usize,
    context: *AssignabilityContext,
) bool {
    if (depth > (if (context.count != 0) @as(usize, 256) else 8)) return false;
    const ext_mask: u16 = IS_FINAL | IS_APPENDABLE | IS_MUTABLE;
    if ((reader.flags & ext_mask) != (writer.flags & ext_mask)) return false;
    if (!typeNodeAssignableNodes(reader.nodes[0..], reader.disc_node, writer.nodes[0..], writer.disc_node, depth, options, resolver, context)) return false;
    if ((reader.disc_flags & IS_KEY) != (writer.disc_flags & IS_KEY)) return false;

    var matched_any = false;
    for (reader.members[0..reader.count]) |rm| {
        for (writer.members[0..writer.count]) |wm| {
            if (rm.id != wm.id) continue;
            matched_any = true;
            if (!options.ignore_member_names and !std.mem.eql(u8, &rm.name_hash, &wm.name_hash)) return false;
            if ((reader.flags & ext_mask) == IS_FINAL or options.prevent_type_widening) {
                if (rm.label_count != wm.label_count) return false;
                var li: usize = 0;
                while (li < rm.label_count) : (li += 1) {
                    if (rm.labels[li] != wm.labels[li]) return false;
                }
            }
            if (!typeNodeAssignableNodes(reader.nodes[0..], rm.type_node, writer.nodes[0..], wm.type_node, depth + 1, options, resolver, context)) return false;
            break;
        }
    }
    for (writer.members[0..writer.count]) |wm| {
        var found = false;
        for (reader.members[0..reader.count]) |rm| {
            if (rm.id == wm.id) {
                found = true;
                break;
            }
        }
        if (found) continue;
        var has_default = false;
        for (reader.members[0..reader.count]) |rm| {
            if ((rm.flags & IS_DEFAULT) != 0) {
                has_default = true;
                break;
            }
        }
        if (!has_default or options.prevent_type_widening) return false;
    }
    return matched_any;
}

/// XTypes collection bound assignability: an unbounded reader (bound 0)
/// accepts any writer; a bounded reader accepts only a bounded writer whose
/// bound it can accommodate.
fn boundAssignable(reader_bound: u32, writer_bound: u32) bool {
    return reader_bound == 0 or (writer_bound != 0 and reader_bound >= writer_bound);
}

/// TypeConsistencyEnforcement options that affect assignability. The
/// defaults match the DDS-XTypes policy: coercion allowed, string and
/// sequence bounds ignored, member names checked.
pub const AssignabilityOptions = struct {
    ignore_sequence_bounds: bool = true,
    ignore_string_bounds: bool = true,
    ignore_member_names: bool = false,
    prevent_type_widening: bool = false,
    force_type_validation: bool = false,
    /// Endpoint matching enables this only for peers that advertise the
    /// ddsz flat-primitive coercion capability; the public assignability
    /// helpers keep it off unless the caller opts in.
    allow_primitive_widening: bool = false,
};

/// Optional resolver for nested type objects. Endpoint matching passes the
/// participant's type-object map so nested structs and bitsets can be checked
/// recursively instead of requiring identical minimal type ids.
pub const TypeObjectResolver = struct {
    ctx: *anyopaque,
    lookup: *const fn (ctx: *anyopaque, hash: [14]u8, scc_length: i32, scc_index: i32) ?[]const u8,
};

fn minimalTypeKind(object: []const u8) ?u8 {
    var c = Cursor{ .data = object };
    _ = c.readU32() catch return null;
    if ((c.readU8() catch return null) != EK_MINIMAL) return null;
    return c.readU8() catch null;
}

fn nestedAssignable(
    reader_object: []const u8,
    writer_object: []const u8,
    depth: usize,
    options: AssignabilityOptions,
    resolver: TypeObjectResolver,
    context: *AssignabilityContext,
) bool {
    const reader_kind = minimalTypeKind(reader_object) orelse return false;
    const writer_kind = minimalTypeKind(writer_object) orelse return false;
    if (reader_kind != writer_kind) return false;
    return switch (reader_kind) {
        TK_STRUCTURE => blk: {
            const reader = parseMinimalStruct(reader_object) orelse break :blk false;
            const writer = parseMinimalStruct(writer_object) orelse break :blk false;
            break :blk assignableDepth(&reader, &writer, options, resolver, depth, context);
        },
        TK_BITSET => blk: {
            const reader = parseMinimalBitset(reader_object) orelse break :blk false;
            const writer = parseMinimalBitset(writer_object) orelse break :blk false;
            break :blk bitsetAssignableWithOptions(&reader, &writer, options);
        },
        TK_ENUM => blk: {
            const reader = parseMinimalEnum(reader_object) orelse break :blk false;
            const writer = parseMinimalEnum(writer_object) orelse break :blk false;
            break :blk enumAssignableWithOptions(&reader, &writer, options);
        },
        TK_BITMASK => blk: {
            const reader = parseMinimalBitmask(reader_object) orelse break :blk false;
            const writer = parseMinimalBitmask(writer_object) orelse break :blk false;
            break :blk bitmaskAssignableWithOptions(&reader, &writer, options);
        },
        TK_UNION => blk: {
            const reader = parseMinimalUnion(reader_object) orelse break :blk false;
            const writer = parseMinimalUnion(writer_object) orelse break :blk false;
            break :blk unionAssignableWithResolverCtx(&reader, &writer, options, resolver, depth, context);
        },
        else => false,
    };
}

fn typeNodeAssignableNodes(
    reader_nodes: []const TypeIdNode,
    ri: u16,
    writer_nodes: []const TypeIdNode,
    wi: u16,
    depth: usize,
    options: AssignabilityOptions,
    resolver: ?TypeObjectResolver,
    context: *AssignabilityContext,
) bool {
    if (depth > (if (context.count != 0) @as(usize, 256) else 8)) return false;
    const rn = reader_nodes[ri];
    const wn = writer_nodes[wi];
    if (isPrimitiveKind(rn.kind) or isPrimitiveKind(wn.kind)) {
        if (!isPrimitiveKind(rn.kind) or !isPrimitiveKind(wn.kind)) return false;
        if (rn.kind == wn.kind) return true;
        if (!options.allow_primitive_widening or options.prevent_type_widening) return false;
        return primitiveWidens(rn.kind, wn.kind);
    }
    if (isStringKind(rn.kind) or isStringKind(wn.kind)) {
        if (!(isStringKind(rn.kind) and isStringKind(wn.kind))) return false;
        // string8 and string16 are distinct types.
        if (isString16Kind(rn.kind) != isString16Kind(wn.kind)) return false;
        if (!options.ignore_string_bounds and !boundAssignable(rn.bound, wn.bound)) return false;
        return true;
    }
    if (isSequenceKind(rn.kind) or isSequenceKind(wn.kind)) {
        if (!(isSequenceKind(rn.kind) and isSequenceKind(wn.kind))) return false;
        if (!options.ignore_sequence_bounds and !boundAssignable(rn.bound, wn.bound)) return false;
        return typeNodeAssignableNodes(reader_nodes, rn.element orelse return false, writer_nodes, wn.element orelse return false, depth + 1, options, resolver, context);
    }
    if (isArrayKind(rn.kind) or isArrayKind(wn.kind)) {
        if (!(isArrayKind(rn.kind) and isArrayKind(wn.kind))) return false;
        if (rn.bound_count != wn.bound_count) return false;
        var di: usize = 0;
        while (di < rn.bound_count) : (di += 1) {
            if (rn.bounds[di] != wn.bounds[di]) return false;
        }
        return typeNodeAssignableNodes(reader_nodes, rn.element orelse return false, writer_nodes, wn.element orelse return false, depth + 1, options, resolver, context);
    }
    if (isMapKind(rn.kind) or isMapKind(wn.kind)) {
        if (!(isMapKind(rn.kind) and isMapKind(wn.kind))) return false;
        if (!options.ignore_sequence_bounds and !boundAssignable(rn.bound, wn.bound)) return false;
        if (!typeNodeAssignableNodes(reader_nodes, rn.key orelse return false, writer_nodes, wn.key orelse return false, depth + 1, options, resolver, context)) return false;
        return typeNodeAssignableNodes(reader_nodes, rn.element orelse return false, writer_nodes, wn.element orelse return false, depth + 1, options, resolver, context);
    }
    if (rn.kind != wn.kind) return false;
    if (std.mem.eql(u8, &rn.hash, &wn.hash) and rn.scc_length == wn.scc_length and rn.scc_index == wn.scc_index) return true;
    const res = resolver orelse return false;
    const pair = SccPair{
        .reader_hash = rn.hash,
        .reader_length = rn.scc_length,
        .reader_index = rn.scc_index,
        .writer_hash = wn.hash,
        .writer_length = wn.scc_length,
        .writer_index = wn.scc_index,
    };
    if (context.contains(pair)) return true;
    context.add(pair);
    const reader_object = res.lookup(res.ctx, rn.hash, rn.scc_length, rn.scc_index) orelse return false;
    const writer_object = res.lookup(res.ctx, wn.hash, wn.scc_length, wn.scc_index) orelse return false;
    return nestedAssignable(reader_object, writer_object, depth + 1, options, res, context);
}

fn typeNodeAssignable(
    reader: *const StructInfo,
    ri: u16,
    writer: *const StructInfo,
    wi: u16,
    depth: usize,
    options: AssignabilityOptions,
    resolver: ?TypeObjectResolver,
    context: *AssignabilityContext,
) bool {
    return typeNodeAssignableNodes(reader.nodes[0..], ri, writer.nodes[0..], wi, depth, options, resolver, context);
}

/// XTypes member name/id consistency rule: members with the same id must
/// have the same name and members with the same name must have the same id.
fn memberNamesConsistent(reader: *const StructInfo, writer: *const StructInfo) bool {
    for (reader.members[0..reader.count]) |rm| {
        for (writer.members[0..writer.count]) |wm| {
            const same_id = rm.id == wm.id;
            const same_name = std.mem.eql(u8, &rm.name_hash, &wm.name_hash);
            if (same_id != same_name) return false;
        }
    }
    return true;
}

/// XTypes assignability for the struct subset ddsz generates: the reader type
/// must be able to read data serialized as the writer type. Uses the DDS
/// TypeConsistencyEnforcement defaults.
pub fn assignable(reader: *const StructInfo, writer: *const StructInfo) bool {
    return assignableWithOptions(reader, writer, .{});
}

pub fn assignableWithOptions(
    reader: *const StructInfo,
    writer: *const StructInfo,
    options: AssignabilityOptions,
) bool {
    return assignableWithResolver(reader, writer, options, null);
}

pub fn assignableWithResolver(
    reader: *const StructInfo,
    writer: *const StructInfo,
    options: AssignabilityOptions,
    resolver: ?TypeObjectResolver,
) bool {
    var context = AssignabilityContext{};
    return assignableDepth(reader, writer, options, resolver, 0, &context);
}

fn assignableDepth(
    reader: *const StructInfo,
    writer: *const StructInfo,
    options: AssignabilityOptions,
    resolver: ?TypeObjectResolver,
    depth: usize,
    context: *AssignabilityContext,
) bool {
    if (depth > (if (context.count != 0) @as(usize, 256) else 8)) return false;
    const ext_mask: u16 = IS_FINAL | IS_APPENDABLE | IS_MUTABLE;
    const r_ext = reader.flags & ext_mask;
    const w_ext = writer.flags & ext_mask;
    if (r_ext == IS_FINAL and w_ext != IS_FINAL) return false;
    if (r_ext == IS_APPENDABLE and w_ext == IS_MUTABLE) return false;
    if (!options.ignore_member_names and !memberNamesConsistent(reader, writer)) return false;
    if (r_ext == IS_FINAL) {
        if (reader.count != writer.count) return false;
        for (reader.members[0..reader.count], writer.members[0..writer.count]) |rm, wm| {
            if (rm.id != wm.id) return false;
            if (!typeNodeAssignable(reader, rm.type_node, writer, wm.type_node, depth, options, resolver, context)) return false;
        }
        return true;
    }
    for (reader.members[0..reader.count]) |rm| {
        for (writer.members[0..writer.count]) |wm| {
            if (rm.id != wm.id) continue;
            if (!typeNodeAssignable(reader, rm.type_node, writer, wm.type_node, depth, options, resolver, context)) return false;
            break;
        }
        // A member the reader adds is absent from the writer payload; the
        // XCDR2 decoder fills it from its IDL `@default` (or zero). This is
        // the appendable/mutable evolution CycloneDDS 0.10.5 also accepts.
    }
    // Type widening: a non-optional writer member that the reader does not
    // know is only acceptable when the reader allows type widening.
    if (options.prevent_type_widening) {
        for (writer.members[0..writer.count]) |wm| {
            if ((wm.flags & IS_OPTIONAL) != 0) continue;
            var found = false;
            for (reader.members[0..reader.count]) |rm| {
                if (rm.id == wm.id) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
    }
    return true;
}

pub const TypeIdentifierInfo = union(enum) {
    none,
    /// Primitive type kind (`TK_*`) or a plain type identifier kind.
    kind: u8,
    hash: struct {
        kind: u8,
        bytes: [14]u8,
    },
    /// Strongly connected component TypeIdentifier (length-one components
    /// are generated by the typed API; longer components are preserved).
    scc: struct {
        kind: u8,
        bytes: [14]u8,
        length: i32,
        index: i32,
    },
};

pub const Parsed = struct {
    minimal: TypeIdentifierInfo = .none,
    minimal_size: u32 = 0,
    complete: TypeIdentifierInfo = .none,
    complete_size: u32 = 0,
};

const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn padTo(self: *Cursor, n: usize) !void {
        const rem = self.pos % n;
        if (rem != 0) self.pos += n - rem;
        if (self.pos > self.data.len) return error.EndOfBuffer;
    }

    fn readU8(self: *Cursor) !u8 {
        if (self.pos >= self.data.len) return error.EndOfBuffer;
        const value = self.data[self.pos];
        self.pos += 1;
        return value;
    }

    fn readU16(self: *Cursor) !u16 {
        try self.padTo(2);
        if (self.pos + 2 > self.data.len) return error.EndOfBuffer;
        const value = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return value;
    }

    fn readU32(self: *Cursor) !u32 {
        try self.padTo(4);
        if (self.pos + 4 > self.data.len) return error.EndOfBuffer;
        const value = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return value;
    }

    fn readBytes(self: *Cursor, n: usize) ![]const u8 {
        if (self.pos + n > self.data.len) return error.EndOfBuffer;
        const value = self.data[self.pos..][0..n];
        self.pos += n;
        return value;
    }

    fn skip(self: *Cursor, n: usize) !void {
        if (self.pos + n > self.data.len) return error.EndOfBuffer;
        self.pos += n;
    }
};

fn readSccRef(c: *Cursor) !TypeIdRef {
    const length = try c.readU32();
    if (length > c.data.len - c.pos) return error.InvalidTypeIdentifier;
    const end = c.pos + length;
    const outer = c.data;
    c.data = c.data[0..end];
    defer c.data = outer;
    const kind = try c.readU8();
    if (kind != EK_MINIMAL and kind != EK_COMPLETE) return error.InvalidTypeIdentifier;
    const hash = (try c.readBytes(14))[0..14].*;
    const count: i32 = @bitCast(try c.readU32());
    const index: i32 = @bitCast(try c.readU32());
    if (count <= 0 or index <= 0 or index > count) return error.InvalidTypeIdentifier;
    c.pos = end;
    return .{ .kind = kind, .hash = hash, .scc_length = count, .scc_index = index };
}

fn readTypeIdentifier(c: *Cursor) !TypeIdentifierInfo {
    return readTypeIdentifierDepth(c, 0);
}

fn readTypeIdentifierDepth(c: *Cursor, depth: usize) anyerror!TypeIdentifierInfo {
    if (depth > 16) return error.InvalidTypeIdentifier;
    const kind = try c.readU8();
    switch (kind) {
        TK_NONE, TK_BOOLEAN, TK_BYTE, TK_INT8, TK_UINT8, TK_INT16, TK_INT32, TK_INT64, TK_UINT16, TK_UINT32, TK_UINT64, TK_FLOAT32, TK_FLOAT64, TK_FLOAT128, TK_CHAR8, TK_CHAR16 => return .{ .kind = kind },
        EK_MINIMAL, EK_COMPLETE => {
            const hash = try c.readBytes(14);
            var bytes: [14]u8 = undefined;
            @memcpy(&bytes, hash);
            return .{ .hash = .{ .kind = kind, .bytes = bytes } };
        },
        TI_STRING8_SMALL, TI_STRING16_SMALL => {
            _ = try c.readU8();
            return .{ .kind = kind };
        },
        TI_STRING8_LARGE, TI_STRING16_LARGE => {
            _ = try c.readU32();
            return .{ .kind = kind };
        },
        TI_PLAIN_SEQUENCE_SMALL, TI_PLAIN_SEQUENCE_LARGE => {
            _ = try c.readU8(); // PlainCollectionHeader.equiv_kind
            _ = try c.readU16(); // element_flags
            if (kind == TI_PLAIN_SEQUENCE_SMALL) {
                _ = try c.readU8();
            } else {
                _ = try c.readU32();
            }
            _ = try readTypeIdentifierDepth(c, depth + 1);
            return .{ .kind = kind };
        },
        TI_PLAIN_ARRAY_SMALL, TI_PLAIN_ARRAY_LARGE => {
            _ = try c.readU8();
            _ = try c.readU16();
            const count = try c.readU32();
            if (count > 64) return error.InvalidTypeIdentifier;
            if (kind == TI_PLAIN_ARRAY_SMALL) {
                try c.skip(count);
            } else {
                try c.skip(count * 4);
            }
            _ = try readTypeIdentifierDepth(c, depth + 1);
            return .{ .kind = kind };
        },
        TI_PLAIN_MAP_SMALL, TI_PLAIN_MAP_LARGE => {
            _ = try c.readU8();
            _ = try c.readU16();
            if (kind == TI_PLAIN_MAP_SMALL) {
                _ = try c.readU8();
            } else {
                _ = try c.readU32();
            }
            _ = try readTypeIdentifierDepth(c, depth + 1);
            _ = try c.readU16(); // key_flags
            _ = try readTypeIdentifierDepth(c, depth + 1);
            return .{ .kind = kind };
        },
        TI_STRONGLY_CONNECTED_COMPONENT => {
            const id = try readSccRef(c);
            return .{ .scc = .{ .kind = id.kind, .bytes = id.hash, .length = id.scc_length, .index = id.scc_index } };
        },
        else => return error.InvalidTypeIdentifier,
    }
}

fn readDependenciesMember(c: *Cursor, parsed: *Parsed, comptime minimal: bool) !void {
    const header = try c.readU32();
    const length_code = (header >> 28) & 0x7;
    const member_id = header & 0x0FFFFFFF;
    const expected_id = if (minimal) TYPE_INFO_MINIMAL_ID else TYPE_INFO_COMPLETE_ID;
    if (member_id != expected_id) return error.InvalidTypeInformation;
    const member_length: usize = switch (length_code) {
        4 => try c.readU32(),
        5 => blk: {
            // LC5 shares the appendable member's own DHEADER. FastDDS
            // uses this legal shorter header for TypeInformation.
            const at = c.pos;
            const size = try c.readU32();
            c.pos = at;
            break :blk @as(usize, size) + 4;
        },
        else => return error.InvalidTypeInformation,
    };
    if (member_length > c.data.len - c.pos) return error.EndOfBuffer;
    const member_end = c.pos + member_length;
    // TypeIdentifierWithDependencies (APPENDABLE).
    const deps_length = try c.readU32();
    const deps_end = c.pos + deps_length;
    if (deps_end > member_end) return error.InvalidTypeInformation;
    // TypeIdentifierWithSize (APPENDABLE).
    const with_size_length = try c.readU32();
    const with_size_end = c.pos + with_size_length;
    if (with_size_end > deps_end) return error.InvalidTypeInformation;
    const id = try readTypeIdentifier(c);
    const size = if (with_size_end >= c.pos + 4) try c.readU32() else 0;
    if (minimal) {
        parsed.minimal = id;
        parsed.minimal_size = size;
    } else {
        parsed.complete = id;
        parsed.complete_size = size;
    }
    // dependent_typeid_count and the dependent sequence are not needed for
    // identifying the type; skip to the end of the member.
    c.pos = member_end;
}

/// Parse the `PID_TYPE_INFORMATION` payload peers advertise in SEDP.
pub fn parseTypeInformation(data: []const u8) ?Parsed {
    return parseTypeInformationStandard(data) orelse parseTypeInformationLegacy(data);
}

fn parseTypeInformationStandard(data: []const u8) ?Parsed {
    var c = Cursor{ .data = data };
    const info_length = c.readU32() catch return null;
    const end = c.pos + info_length;
    if (end > data.len) return null;
    c.data = c.data[0..end];
    var parsed = Parsed{};
    readDependenciesMember(&c, &parsed, true) catch return null;
    readDependenciesMember(&c, &parsed, false) catch return null;
    return parsed;
}

const LegacyDependency = struct {
    id: TypeIdentifierInfo,
    size: u32,
};

fn readLegacyTypeIdWithSize(c: *Cursor) ?LegacyDependency {
    const id = readTypeIdentifier(c) catch return null;
    c.padTo(4) catch return null;
    const size = c.readU32() catch return null;
    return .{ .id = id, .size = size };
}

fn readLegacyDependencies(c: *Cursor) ?LegacyDependency {
    const with_size = readLegacyTypeIdWithSize(c) orelse return null;
    _ = c.readU32() catch return null; // dependent_typeid_count
    const count = c.readU32() catch return null;
    if (count > 64) return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        _ = readLegacyTypeIdWithSize(c) orelse return null;
    }
    return with_size;
}

/// FastDDS 2.6 serializes TypeInformation as a CDR-encapsulated plain struct
/// (no XCDR2 delimiter/EMHEADER framing): minimal dependencies, then complete
/// dependencies, each as TypeIdentifierWithSize + dependent count + sequence.
pub fn parseTypeInformationLegacy(data: []const u8) ?Parsed {
    // FastDDS prefixes the TypeInformation with a 4-byte CDR encapsulation.
    if (data.len < 4) return null;
    var c = Cursor{ .data = data[4..] };
    const minimal = readLegacyDependencies(&c) orelse return null;
    const complete = readLegacyDependencies(&c) orelse return null;
    return .{
        .minimal = minimal.id,
        .minimal_size = minimal.size,
        .complete = complete.id,
        .complete_size = complete.size,
    };
}

const OracleSample = struct {
    key: u32,
    seq: u32,
    baggage: [8]u8,
};

// XTypes TypeInformation generated by CycloneDDS 0.10.5 `idlc` for:
//   module oracle { @final struct OracleSample {
//     @key unsigned long key; unsigned long seq; octet baggage[8]; }; };
// It is the byte-exact reference for the same member layout.
const oracle_type_info = [_]u8{
    0x60, 0x00, 0x00, 0x00, 0x01, 0x10, 0x00, 0x40, 0x28, 0x00, 0x00, 0x00,
    0x24, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0xac, 0xa9, 0xf6,
    0x89, 0x54, 0xc8, 0x85, 0x6c, 0xc6, 0x86, 0xc1, 0x2a, 0x6a, 0xf9, 0x00,
    0x52, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x40, 0x28, 0x00, 0x00, 0x00,
    0x24, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0xee, 0x76, 0x87,
    0x0b, 0x00, 0x31, 0xba, 0xb2, 0x42, 0x82, 0xee, 0x58, 0xd2, 0x7f, 0x00,
    0x8a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
};

const oracle_minimal_object = [_]u8{
    0x4e, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x3e, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x31, 0x00, 0x07, 0x3c,
    0x6e, 0x0b, 0x8a, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0xe0, 0x68, 0xc2, 0xde, 0x00, 0x16, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x90, 0xf3, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x08, 0x02, 0xc7, 0xad, 0xc2, 0xf1,
};
const oracle_complete_object = [_]u8{
    0x86, 0x00, 0x00, 0x00, 0xf2, 0x51, 0x01, 0x00, 0x1d, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x15, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x4f, 0x72, 0x61, 0x63, 0x6c, 0x65, 0x53, 0x61,
    0x6d, 0x70, 0x6c, 0x65, 0x00, 0x00, 0x00, 0x00, 0x5a, 0x00, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x00, 0x12, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x31, 0x00, 0x07, 0x00, 0x04, 0x00, 0x00, 0x00, 0x6b, 0x65, 0x79, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x12, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0x00, 0x04, 0x00, 0x00, 0x00, 0x73, 0x65, 0x71, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x90, 0xf3, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x08, 0x02, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x62, 0x61, 0x67, 0x67,
    0x61, 0x67, 0x65, 0x00, 0x00, 0x00,
};

test "minimal TypeObject matches the CycloneDDS reference" {
    const object = minimalTypeObject(OracleSample, &.{"key"}).?;
    try std.testing.expectEqualSlices(u8, &oracle_minimal_object, object.slice());
    const hash = typeHash(object.slice());
    try std.testing.expectEqualSlices(u8, &.{ 0xac, 0xa9, 0xf6, 0x89, 0x54, 0xc8, 0x85, 0x6c, 0xc6, 0x86, 0xc1, 0x2a, 0x6a, 0xf9 }, &hash);
}

test "type information parses the CycloneDDS reference" {
    const parsed = parseTypeInformation(&oracle_type_info).?;
    try std.testing.expectEqual(@as(u8, EK_MINIMAL), parsed.minimal.hash.kind);
    try std.testing.expectEqualSlices(u8, &.{ 0xac, 0xa9, 0xf6, 0x89, 0x54, 0xc8, 0x85, 0x6c, 0xc6, 0x86, 0xc1, 0x2a, 0x6a, 0xf9 }, &parsed.minimal.hash.bytes);
    try std.testing.expectEqual(@as(u32, 82), parsed.minimal_size);
    try std.testing.expectEqual(@as(u8, EK_COMPLETE), parsed.complete.hash.kind);
    try std.testing.expectEqual(@as(u32, 138), parsed.complete_size);
}

test "legacy FastDDS TypeInformation parses" {
    const data = [_]u8{
        0x00, 0x01, 0x00, 0x00,
        0xf1, 1,    2,    3,
        4,    5,    6,    7,
        8,    9,    10,   11,
        12,   13,   14,   0,
        0x34, 0x12, 0,    0,
        0xff, 0xff, 0xff, 0xff,
        0,    0,    0,    0,
        0xf2, 21,   22,   23,
        24,   25,   26,   27,
        28,   29,   30,   31,
        32,   33,   34,   0,
        0x78, 0x56, 0,    0,
        0xff, 0xff, 0xff, 0xff,
        0,    0,    0,    0,
    };
    const parsed = parseTypeInformation(&data).?;
    try std.testing.expectEqual(@as(u8, EK_MINIMAL), parsed.minimal.hash.kind);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 }, &parsed.minimal.hash.bytes);
    try std.testing.expectEqual(@as(u32, 0x1234), parsed.minimal_size);
    try std.testing.expectEqual(@as(u8, EK_COMPLETE), parsed.complete.hash.kind);
    try std.testing.expectEqualSlices(u8, &.{ 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34 }, &parsed.complete.hash.bytes);
    try std.testing.expectEqual(@as(u32, 0x5678), parsed.complete_size);
}

test "generated complete TypeObject matches the CycloneDDS reference" {
    const object = completeTypeObject(OracleSample, &.{"key"}, "oracle::OracleSample").?;
    try std.testing.expectEqualSlices(u8, &oracle_complete_object, object.slice());
    const hash = typeHash(object.slice());
    try std.testing.expectEqualSlices(u8, &.{ 0xee, 0x76, 0x87, 0x0b, 0x00, 0x31, 0xba, 0xb2, 0x42, 0x82, 0xee, 0x58, 0xd2, 0x7f }, &hash);
}

test "generated type information matches the CycloneDDS reference" {
    const minimal = minimalTypeObject(OracleSample, &.{"key"}).?;
    const complete = completeTypeObject(OracleSample, &.{"key"}, "oracle::OracleSample").?;
    const generated = typeInformationFrom(minimal.slice(), complete.slice());
    try std.testing.expectEqualSlices(u8, &oracle_type_info, generated.slice());
    const parsed = parseTypeInformation(generated.slice()).?;
    try std.testing.expectEqual(@as(u32, oracle_minimal_object.len), parsed.minimal_size);
    try std.testing.expectEqual(@as(u32, oracle_complete_object.len), parsed.complete_size);
}

test "unsupported types are not advertised" {
    const WithEnum = struct { value: enum(u8) { a, b } };
    try std.testing.expect(minimalTypeObject(WithEnum, &.{}) == null);
    const Nested = struct { inner: struct { x: u32 } };
    try std.testing.expect(minimalTypeObject(Nested, &.{}) == null);
}

test "plain type identifiers consume their payload" {
    // TI_STRING8_SMALL + bound.
    const string_id = [_]u8{ TI_STRING8_SMALL, 0xFF };
    var string_cursor = Cursor{ .data = &string_id };
    const parsed_string = try readTypeIdentifier(&string_cursor);
    try std.testing.expectEqual(@as(u8, TI_STRING8_SMALL), parsed_string.kind);
    try std.testing.expectEqual(@as(usize, 2), string_cursor.pos);

    // TI_PLAIN_ARRAY_SMALL: header, one SBound, then an octet element id.
    const array_id = [_]u8{
        TI_PLAIN_ARRAY_SMALL, 0xF3, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x08, TK_BYTE,
    };
    var array_cursor = Cursor{ .data = &array_id };
    const parsed_array = try readTypeIdentifier(&array_cursor);
    try std.testing.expectEqual(@as(u8, TI_PLAIN_ARRAY_SMALL), parsed_array.kind);
    try std.testing.expectEqual(array_id.len, array_cursor.pos);
}

test "unknown type identifiers are rejected instead of misparsed" {
    const unknown = [_]u8{0xEE};
    var cursor = Cursor{ .data = &unknown };
    try std.testing.expectError(error.InvalidTypeIdentifier, readTypeIdentifier(&cursor));
}

// Captured CycloneDDS 0.10.5 TypeLookup getTypes request payload (the DATA
// payload after the RTPS header/submessage) asking for the oracle sample type.
const oracle_lookup_request = [_]u8{
    0x00, 0x07, 0x00, 0x01, 0x5f, 0x6d, 0x10, 0x01, 0x8e, 0xee, 0x30, 0x03,
    0xae, 0xfd, 0x6f, 0xae, 0xc3, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x31, 0x00, 0x00, 0x00, 0x64, 0x64, 0x73, 0x2e,
    0x62, 0x75, 0x69, 0x6c, 0x74, 0x69, 0x6e, 0x2e, 0x54, 0x4f, 0x53, 0x2e,
    0x35, 0x61, 0x35, 0x61, 0x62, 0x38, 0x39, 0x35, 0x65, 0x30, 0x33, 0x32,
    0x63, 0x35, 0x35, 0x35, 0x63, 0x66, 0x62, 0x35, 0x66, 0x62, 0x35, 0x38,
    0x30, 0x30, 0x30, 0x30, 0x30, 0x31, 0x63, 0x31, 0x00, 0x00, 0x00, 0x00,
    0x23, 0x00, 0x00, 0x00, 0xd3, 0x52, 0x82, 0x01, 0x1b, 0x00, 0x00, 0x00,
    0x65, 0x60, 0x53, 0x5c, 0x13, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0xf1, 0xac, 0xa9, 0xf6, 0x89, 0x54, 0xc8, 0x85, 0x6c, 0xc6, 0x86, 0xc1,
    0x2a, 0x6a, 0xf9, 0x00,
};

test "TypeLookup request parsing matches the CycloneDDS capture" {
    const request = parseTypeLookupRequest(&oracle_lookup_request).?;
    try std.testing.expectEqual(@as(usize, 1), request.id_count);
    try std.testing.expectEqualSlices(u8, &.{ 0xac, 0xa9, 0xf6, 0x89, 0x54, 0xc8, 0x85, 0x6c, 0xc6, 0x86, 0xc1, 0x2a, 0x6a, 0xf9 }, &request.ids[0].hash);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x07, 0x00, 0x01 }, &request.encapsulation);
    // The request identity must be preserved verbatim for the reply.
    try std.testing.expectEqualSlices(u8, &.{
        0x5f, 0x6d, 0x10, 0x01, 0x8e, 0xee, 0x30, 0x03, 0xae, 0xfd, 0x6f, 0xae,
        0xc3, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    }, &request.request_id);
}

test "TypeLookup round-trips SCC identifiers" {
    const hash = [_]u8{0x11} ** 14;
    const request = buildTypeLookupRequest(
        [_]u8{0x22} ** 24,
        "dds.builtin.TOS",
        &.{.{
            .hash = hash,
            .kind = EK_MINIMAL,
            .scc_length = 2,
            .scc_index = 1,
        }},
    );
    const parsed = parseTypeLookupRequest(request.slice()).?;
    try std.testing.expectEqual(@as(usize, 1), parsed.id_count);
    try std.testing.expectEqualSlices(u8, &hash, &parsed.ids[0].hash);
    try std.testing.expectEqual(@as(i32, 2), parsed.ids[0].scc_length);
    try std.testing.expectEqual(@as(i32, 1), parsed.ids[0].scc_index);

    const object = minimalTypeObject(OracleSample, &.{}).?;
    const pair = TypeObjectPair{
        .hash = hash,
        .scc_length = 2,
        .scc_index = 2,
        .object = object.slice(),
    };
    const reply = buildTypeLookupReply(parsed, &.{pair});
    const parsed_reply = parseTypeLookupReply(reply.slice()).?;
    try std.testing.expectEqual(@as(usize, 1), parsed_reply.count);
    try std.testing.expectEqualSlices(u8, &hash, &parsed_reply.pairs[0].hash);
    try std.testing.expectEqual(@as(i32, 2), parsed_reply.pairs[0].scc_length);
    try std.testing.expectEqual(@as(i32, 2), parsed_reply.pairs[0].scc_index);
    try std.testing.expectEqualSlices(u8, object.slice(), parsed_reply.pairs[0].object);
}

test "TypeLookup reply embeds the requested TypeObject" {
    const minimal = minimalTypeObject(OracleSample, &.{"key"}).?;
    const pair = TypeObjectPair{ .hash = typeHash(minimal.slice()), .object = minimal.slice() };
    const reply = buildTypeLookupReply(.{
        .encapsulation = .{ 0x00, 0x07, 0x00, 0x01 },
        .request_id = [_]u8{0xAA} ** 24,
        .id_count = 1,
        .ids = blk: {
            var ids: [16]TypeIdRef = undefined;
            ids[0] = .{ .hash = pair.hash };
            break :blk ids;
        },
    }, &.{pair});
    // Header (4) + reply header (28) + mutable return DHEADER + disc (8) +
    // result DHEADER + disc (8) + out DHEADER (4) + types member (4+4+4+98)
    // + padding (2) + complete member (4+4+4).
    try std.testing.expectEqual(@as(usize, 176), reply.slice().len);
    // The reply keeps the request representation but zeroes the options.
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x07, 0x00, 0x00 }, reply.slice()[0..4]);
    try std.testing.expectEqualSlices(u8, &[_]u8{0xAA} ** 24, reply.slice()[4..28]);
    // The reply's mutable DHEADERs must describe their bodies.
    try std.testing.expectEqual(@as(u32, 140), std.mem.readInt(u32, reply.slice()[32..36], .little));
    try std.testing.expectEqual(@as(u32, 132), std.mem.readInt(u32, reply.slice()[40..44], .little));
    try std.testing.expectEqual(@as(u32, 124), std.mem.readInt(u32, reply.slice()[48..52], .little));
}

test "TypeLookup reply round-trips through the parser" {
    const minimal = minimalTypeObject(OracleSample, &.{"key"}).?;
    const pair = TypeObjectPair{ .hash = typeHash(minimal.slice()), .object = minimal.slice() };
    const reply = buildTypeLookupReply(.{
        .encapsulation = .{ 0x00, 0x07, 0x00, 0x00 },
        .request_id = [_]u8{0x5A} ** 24,
        .id_count = 1,
        .ids = blk: {
            var ids: [16]TypeIdRef = undefined;
            ids[0] = .{ .hash = pair.hash };
            break :blk ids;
        },
    }, &.{pair});
    const parsed = parseTypeLookupReply(reply.slice()).?;
    try std.testing.expectEqual(@as(usize, 1), parsed.count);
    try std.testing.expectEqualSlices(u8, &pair.hash, &parsed.pairs[0].hash);
    try std.testing.expectEqualSlices(u8, minimal.slice(), parsed.pairs[0].object);
}

test "TypeLookup sequences pack elements without struct alignment" {
    // CDR sequence elements are packed: a struct element does not add
    // alignment of its own, so the second pair starts immediately after the
    // first object (CycloneDDS rejects a padded element).
    const object_a = [_]u8{ 0x0b, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
    const object_b = [_]u8{ 0x0b, 0, 0, 0, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 };
    const pairs = [_]TypeObjectPair{
        .{ .hash = [_]u8{0x11} ** 14, .object = &object_a },
        .{ .hash = [_]u8{0x22} ** 14, .object = &object_b },
    };
    const reply = buildTypeLookupReply(.{
        .encapsulation = .{ 0x00, 0x07, 0x00, 0x00 },
        .request_id = [_]u8{0x33} ** 24,
        .id_count = 0,
    }, &pairs);
    const data = reply.slice();
    // Fixed prefix before the types sequence: 4 encapsulation + 24 request id
    // + 4 remoteEx + 4 return DHEADER + 4 discriminant + 4 result DHEADER
    // + 4 result discriminant + 4 out DHEADER + 4 EMHEADER + 4 seq DHEADER
    // + 4 count = 64.
    const first_id = 64;
    const first_object = first_id + 16; // TypeIdentifier 15 bytes + 1 pad
    const second_id = first_object + object_a.len;
    try std.testing.expectEqual(@as(usize, 95), second_id);
    try std.testing.expectEqual(EK_MINIMAL, data[second_id]);
    try std.testing.expectEqualSlices(u8, &pairs[1].hash, data[second_id + 1 .. second_id + 15]);

    const parsed = parseTypeLookupReply(data).?;
    try std.testing.expectEqual(@as(usize, 2), parsed.count);
    try std.testing.expectEqualSlices(u8, &pairs[0].hash, &parsed.pairs[0].hash);
    try std.testing.expectEqualSlices(u8, &object_a, parsed.pairs[0].object);
    try std.testing.expectEqualSlices(u8, &pairs[1].hash, &parsed.pairs[1].hash);
    try std.testing.expectEqualSlices(u8, &object_b, parsed.pairs[1].object);

    // The request's type_ids sequence follows the same rule.
    const ids = [_]TypeIdRef{
        .{ .hash = [_]u8{0x44} ** 14 },
        .{ .hash = [_]u8{0x55} ** 14 },
    };
    const request = buildTypeLookupRequest([_]u8{0x66} ** 24, "dds.builtin.TOS", &ids);
    const parsed_request = parseTypeLookupRequest(request.slice()).?;
    try std.testing.expectEqual(@as(usize, 2), parsed_request.id_count);
    try std.testing.expectEqualSlices(u8, &ids[0].hash, &parsed_request.ids[0].hash);
    try std.testing.expectEqualSlices(u8, &ids[1].hash, &parsed_request.ids[1].hash);
}

test "minimal struct parsing and assignability" {
    const OtherSample = struct { id: u32, value: u32 };
    const oracle_obj = minimalTypeObject(OracleSample, &.{"key"}).?.slice();
    const other_obj = minimalTypeObject(OtherSample, &.{"id"}).?.slice();

    const oracle_info = parseMinimalStruct(oracle_obj).?;
    try std.testing.expectEqual(@as(u16, IS_FINAL), oracle_info.flags & (IS_FINAL | IS_APPENDABLE | IS_MUTABLE));
    try std.testing.expectEqual(@as(usize, 3), oracle_info.count);
    try std.testing.expectEqual(@as(u32, 0), oracle_info.members[0].id);
    try std.testing.expectEqual(@as(u32, 1), oracle_info.members[1].id);
    try std.testing.expectEqual(@as(u32, 2), oracle_info.members[2].id);
    const third = oracle_info.nodes[oracle_info.members[2].type_node];
    try std.testing.expectEqual(@as(u8, TI_PLAIN_ARRAY_SMALL), third.kind);
    try std.testing.expectEqual(@as(u8, 1), third.bound_count);
    try std.testing.expectEqual(@as(u32, 8), third.bounds[0]);
    try std.testing.expectEqual(@as(u8, TK_BYTE), oracle_info.nodes[third.element.?].kind);

    try std.testing.expect(assignable(&oracle_info, &oracle_info));
    const other_info = parseMinimalStruct(other_obj).?;
    try std.testing.expect(!assignable(&oracle_info, &other_info));
    try std.testing.expect(!assignable(&other_info, &oracle_info));
}

// CycloneDDS 0.10.5 idlc reference for:
//   module oracle {
//     @final struct Inner { long a; unsigned long b; };
//     @final struct NestedSample {
//       @key unsigned long id; Inner inner; Inner pair[2]; };
//   };
const oracle_nested_info = [_]u8{
    0x90, 0x00, 0x00, 0x00, 0x01, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x40, 0xba, 0x80,
    0x55, 0x81, 0xd6, 0x35, 0x06, 0x4a, 0xa7, 0xb2, 0x31, 0x29, 0x59, 0x00,
    0x70, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0xcf, 0x47, 0x6c,
    0x0a, 0x2f, 0xf0, 0x6f, 0xad, 0xaa, 0x5e, 0x32, 0x49, 0x2b, 0x1c, 0x00,
    0x37, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x41, 0xe1, 0x30,
    0xba, 0x45, 0x80, 0x34, 0xea, 0xdb, 0x49, 0x79, 0x1a, 0x64, 0x23, 0x00,
    0xa3, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x26, 0xef, 0x4d,
    0x11, 0x1a, 0x9a, 0xbf, 0xd2, 0x7e, 0x06, 0x42, 0xf3, 0x18, 0x42, 0x00,
    0x54, 0x00, 0x00, 0x00,
};
const oracle_nested_minimal = [_]u8{
    0x6c, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x5c, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x31, 0x00, 0x07, 0xb8,
    0x0b, 0xb7, 0x74, 0x00, 0x19, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0xf1, 0xcf, 0x47, 0x6c, 0x0a, 0x2f, 0xf0, 0x6f, 0xad, 0xaa,
    0x5e, 0x32, 0x49, 0x2b, 0x1c, 0xea, 0x97, 0x58, 0x6b, 0x00, 0x00, 0x00,
    0x24, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x90, 0xf1,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0xf1, 0xcf, 0x47,
    0x6c, 0x0a, 0x2f, 0xf0, 0x6f, 0xad, 0xaa, 0x5e, 0x32, 0x49, 0x2b, 0x1c,
    0x33, 0xc9, 0xb3, 0x63,
};
const oracle_inner_minimal = [_]u8{
    0x33, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x23, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x04, 0x0c,
    0xc1, 0x75, 0xb9, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0x92, 0xeb, 0x5f, 0xfe,
};

const NestedInner = struct { a: i32, b: u32 };
const NestedSample = struct { id: u32, inner: NestedInner, pair: [2]NestedInner };

test "nested TypeObjects match the CycloneDDS reference" {
    var set = buildTypeSet(NestedSample, &.{"id"}, "oracle::NestedSample").?;
    try std.testing.expectEqual(@as(usize, 2), set.count);
    try std.testing.expectEqualSlices(u8, &oracle_inner_minimal, set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_nested_minimal, set.minimal[1].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0xcf, 0x47, 0x6c, 0x0a, 0x2f, 0xf0, 0x6f, 0xad, 0xaa, 0x5e, 0x32, 0x49, 0x2b, 0x1c }, &set.hashes[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0x40, 0xba, 0x80, 0x55, 0x81, 0xd6, 0x35, 0x06, 0x4a, 0xa7, 0xb2, 0x31, 0x29, 0x59 }, &set.hashes[1]);

    const info = typeInformationSet(&set);
    // The minimal member (dependency list included) must match the oracle;
    // the complete member uses synthesized nested type names.
    try std.testing.expectEqualSlices(u8, oracle_nested_info[4..76], info.slice()[4..76]);
    const parsed = parseTypeInformation(info.slice()).?;
    try std.testing.expectEqual(@as(u32, 0x70), parsed.minimal_size);
    try std.testing.expectEqual(@as(u32, oracle_inner_minimal.len), 55);
}

fn testStringStruct(bound: u32, name_hash: [4]u8) StructInfo {
    var info = StructInfo{ .flags = IS_FINAL, .count = 1 };
    info.nodes[0] = .{
        .kind = if (bound <= 0xff) TI_STRING8_SMALL else TI_STRING8_LARGE,
        .bound = bound,
    };
    info.node_count = 1;
    info.members[0] = .{ .id = 0, .flags = 0, .type_node = 0, .name_hash = name_hash };
    return info;
}

fn testSequenceStruct(bound: u32) StructInfo {
    var info = StructInfo{ .flags = IS_FINAL, .count = 1 };
    info.nodes[0] = .{
        .kind = if (bound <= 0xff) TI_PLAIN_SEQUENCE_SMALL else TI_PLAIN_SEQUENCE_LARGE,
        .bound = bound,
        .element = 1,
    };
    info.nodes[1] = .{ .kind = TK_INT32 };
    info.node_count = 2;
    info.members[0] = .{ .id = 0, .flags = 0, .type_node = 0 };
    return info;
}

test "string and sequence bound assignability" {
    const name = [4]u8{ 1, 2, 3, 4 };
    const strict = AssignabilityOptions{
        .ignore_sequence_bounds = false,
        .ignore_string_bounds = false,
    };
    const unbounded = testStringStruct(0, name);
    const bounded10 = testStringStruct(10, name);
    const bounded20 = testStringStruct(20, name);
    const bounded5 = testStringStruct(5, name);
    try std.testing.expect(assignableWithOptions(&unbounded, &bounded10, strict));
    try std.testing.expect(!assignableWithOptions(&bounded10, &unbounded, strict));
    try std.testing.expect(assignableWithOptions(&bounded20, &bounded10, strict));
    try std.testing.expect(!assignableWithOptions(&bounded5, &bounded10, strict));
    try std.testing.expect(assignableWithOptions(&bounded10, &bounded10, strict));
    // The DDS default ignores string bounds.
    try std.testing.expect(assignable(&bounded10, &unbounded));

    const seq_unbounded = testSequenceStruct(0);
    const seq10 = testSequenceStruct(10);
    const seq20 = testSequenceStruct(20);
    const seq5 = testSequenceStruct(5);
    try std.testing.expect(assignableWithOptions(&seq_unbounded, &seq10, strict));
    try std.testing.expect(!assignableWithOptions(&seq10, &seq_unbounded, strict));
    try std.testing.expect(assignableWithOptions(&seq20, &seq10, strict));
    try std.testing.expect(!assignableWithOptions(&seq5, &seq10, strict));
    try std.testing.expect(assignable(&seq10, &seq_unbounded));
}

fn testAppendableMember(id: u32, name_hash: [4]u8, optional: bool) StructInfo {
    var info = StructInfo{ .flags = IS_APPENDABLE, .count = 1 };
    info.nodes[0] = .{ .kind = TK_INT32 };
    info.node_count = 1;
    info.members[0] = .{
        .id = id,
        .flags = if (optional) IS_OPTIONAL else 0,
        .type_node = 0,
        .name_hash = name_hash,
    };
    return info;
}

test "appendable reader optional members and name/id consistency" {
    const name_a = [4]u8{ 0x0a, 0x0b, 0x0c, 0x0d };
    const name_b = [4]u8{ 0x1a, 0x1b, 0x1c, 0x1d };
    const writer = testAppendableMember(0, name_a, false);

    // Extra optional reader member: assignable.
    var reader = writer;
    reader.members[1] = .{ .id = 1, .flags = IS_OPTIONAL, .type_node = 0, .name_hash = name_b };
    reader.count = 2;
    try std.testing.expect(assignable(&reader, &writer));

    // Extra reader member (optional or required): assignable; the decoder
    // fills it with the declared default or zero.
    reader.members[1].flags = 0;
    try std.testing.expect(assignable(&reader, &writer));

    // A reader member whose name matches a writer member with a different id
    // violates the name/id consistency rule.
    reader.members[1] = .{ .id = 1, .flags = IS_OPTIONAL, .type_node = 0, .name_hash = name_a };
    try std.testing.expect(!assignable(&reader, &writer));
}

test "prevent_type_widening rejects writer-only required members" {
    const name_a = [4]u8{ 0x0a, 0x0b, 0x0c, 0x0d };
    const name_b = [4]u8{ 0x1a, 0x1b, 0x1c, 0x1d };
    const reader = testAppendableMember(0, name_a, false);
    var writer = testAppendableMember(0, name_a, false);
    writer.members[1] = .{ .id = 1, .flags = 0, .type_node = 0, .name_hash = name_b };
    writer.count = 2;
    try std.testing.expect(assignable(&reader, &writer));
    try std.testing.expect(!assignableWithOptions(&reader, &writer, .{ .prevent_type_widening = true }));
}

fn testPrimitiveStruct(comptime kinds: []const u8, comptime flags: []const u16) StructInfo {
    var info = StructInfo{ .flags = IS_FINAL, .count = kinds.len };
    for (kinds, 0..) |kind, i| {
        info.nodes[i] = .{ .kind = kind };
        info.members[i] = .{
            .id = @intCast(i),
            .flags = if (i < flags.len) flags[i] else 0,
            .type_node = @intCast(i),
        };
    }
    info.node_count = kinds.len;
    return info;
}

test "primitive widening table" {
    try std.testing.expect(primitiveWidens(TK_INT8, TK_INT8));
    try std.testing.expect(primitiveWidens(TK_INT16, TK_INT8));
    try std.testing.expect(primitiveWidens(TK_INT32, TK_INT8));
    try std.testing.expect(!primitiveWidens(TK_INT8, TK_INT16));
    try std.testing.expect(!primitiveWidens(TK_INT8, TK_UINT16));
    try std.testing.expect(primitiveWidens(TK_INT16, TK_UINT8));
    try std.testing.expect(primitiveWidens(TK_FLOAT64, TK_INT32));
    try std.testing.expect(!primitiveWidens(TK_FLOAT32, TK_INT32));
    try std.testing.expect(primitiveWidens(TK_FLOAT128, TK_UINT64));
    try std.testing.expect(primitiveWidens(TK_INT16, TK_CHAR8));
    try std.testing.expect(primitiveWidens(TK_INT32, TK_BOOLEAN));
    try std.testing.expect(primitiveWidens(TK_CHAR16, TK_CHAR8));
    try std.testing.expect(primitiveWidens(TK_CHAR8, TK_BYTE));
    try std.testing.expect(!primitiveWidens(TK_BYTE, TK_CHAR8));
    try std.testing.expect(!primitiveWidens(TK_INT32, TI_STRING8_SMALL));
}

test "flat primitive struct predicate and compatibility" {
    const writer = testPrimitiveStruct(&.{ TK_CHAR8, TK_INT32 }, &.{});
    const reader = testPrimitiveStruct(&.{ TK_INT16, TK_INT64 }, &.{});
    try std.testing.expect(flatPrimitiveStruct(&writer));
    try std.testing.expect(flatPrimitiveStruct(&reader));
    try std.testing.expect(flatPrimitiveCompatible(&reader, &writer));
    try std.testing.expect(!flatPrimitiveCompatible(&writer, &reader));

    var appendable = writer;
    appendable.flags = IS_APPENDABLE;
    try std.testing.expect(!flatPrimitiveStruct(&appendable));
    try std.testing.expect(!flatPrimitiveCompatible(&reader, &appendable));

    var optional = writer;
    optional.members[0].flags = IS_OPTIONAL;
    try std.testing.expect(!flatPrimitiveStruct(&optional));

    var string_member = writer;
    string_member.nodes[0].kind = TI_STRING8_SMALL;
    try std.testing.expect(!flatPrimitiveStruct(&string_member));

    // Keyed types are supported when key members keep identical kinds and
    // relative order, so the writer-computed KeyHash stays valid.
    const key_writer = testPrimitiveStruct(&.{ TK_CHAR8, TK_INT32 }, &.{ IS_KEY, 0 });
    const key_reader = testPrimitiveStruct(&.{ TK_CHAR8, TK_INT64 }, &.{ IS_KEY, 0 });
    try std.testing.expect(flatPrimitiveStruct(&key_writer));
    try std.testing.expect(flatPrimitiveCompatible(&key_reader, &key_writer));

    const widened_key = testPrimitiveStruct(&.{ TK_INT16, TK_INT64 }, &.{ IS_KEY, 0 });
    try std.testing.expect(!flatPrimitiveCompatible(&widened_key, &key_writer));

    const missing_key = testPrimitiveStruct(&.{ TK_CHAR8, TK_INT64 }, &.{ 0, 0 });
    try std.testing.expect(!flatPrimitiveCompatible(&missing_key, &key_writer));

    // Two keyed members in a different relative order are rejected.
    const ordered_writer = testPrimitiveStruct(&.{ TK_CHAR8, TK_CHAR8 }, &.{ IS_KEY, IS_KEY });
    var ordered_reader = ordered_writer;
    ordered_reader.members[0] = ordered_writer.members[1];
    ordered_reader.members[1] = ordered_writer.members[0];
    try std.testing.expect(!flatPrimitiveCompatible(&ordered_reader, &ordered_writer));

    // Member id sets must match.
    var missing = writer;
    missing.count = 1;
    try std.testing.expect(!flatPrimitiveCompatible(&reader, &missing));
}

fn testPrimitiveSequenceStruct(comptime element_kind: u8, bound: u32, comptime key: bool) StructInfo {
    var info = StructInfo{ .flags = IS_FINAL, .count = 1 };
    info.nodes[0] = .{ .kind = TI_PLAIN_SEQUENCE_SMALL, .bound = bound, .element = 1 };
    info.nodes[1] = .{ .kind = element_kind };
    info.node_count = 2;
    info.members[0] = .{ .id = 0, .flags = if (key) IS_KEY else 0, .type_node = 0 };
    return info;
}

fn testArrayStruct(comptime element_kind: u8, length: u32, comptime key: bool) StructInfo {
    var info = StructInfo{ .flags = IS_FINAL, .count = 1 };
    info.nodes[0] = .{
        .kind = TI_PLAIN_ARRAY_SMALL,
        .bound_count = 1,
        .element = 1,
    };
    info.nodes[0].bounds[0] = length;
    info.nodes[1] = .{ .kind = element_kind };
    info.node_count = 2;
    info.members[0] = .{ .id = 0, .flags = if (key) IS_KEY else 0, .type_node = 0 };
    return info;
}

fn testMapStruct(comptime key_kind: u8, comptime value_kind: u8, bound: u32, comptime key: bool) StructInfo {
    var info = StructInfo{ .flags = IS_FINAL, .count = 1 };
    info.nodes[0] = .{
        .kind = TI_PLAIN_MAP_SMALL,
        .bound = bound,
        .key = 1,
        .element = 2,
    };
    info.nodes[1] = .{ .kind = key_kind };
    info.nodes[2] = .{ .kind = value_kind };
    info.node_count = 3;
    info.members[0] = .{ .id = 0, .flags = if (key) IS_KEY else 0, .type_node = 0 };
    return info;
}

test "primitive collection widening compatibility" {
    const seq_writer = testPrimitiveSequenceStruct(TK_CHAR8, 0, false);
    const seq_reader = testPrimitiveSequenceStruct(TK_INT16, 0, false);
    try std.testing.expect(coercibleStruct(&seq_reader));
    try std.testing.expect(coercibleCompatible(&seq_reader, &seq_writer));
    try std.testing.expect(!coercibleCompatible(&seq_writer, &seq_reader));

    const bounded_reader = testPrimitiveSequenceStruct(TK_INT16, 4, false);
    const unbounded_writer = testPrimitiveSequenceStruct(TK_CHAR8, 0, false);
    try std.testing.expect(!coercibleCompatible(&bounded_reader, &unbounded_writer));
    const wider_writer = testPrimitiveSequenceStruct(TK_CHAR8, 8, false);
    try std.testing.expect(!coercibleCompatible(&bounded_reader, &wider_writer));
    const fitting_writer = testPrimitiveSequenceStruct(TK_CHAR8, 4, false);
    try std.testing.expect(coercibleCompatible(&bounded_reader, &fitting_writer));

    const array_writer = testArrayStruct(TK_CHAR8, 4, false);
    const array_reader = testArrayStruct(TK_INT16, 4, false);
    try std.testing.expect(coercibleCompatible(&array_reader, &array_writer));
    const array_short = testArrayStruct(TK_INT16, 3, false);
    try std.testing.expect(!coercibleCompatible(&array_short, &array_writer));

    const map_writer = testMapStruct(TK_CHAR8, TK_CHAR8, 0, false);
    const map_reader = testMapStruct(TK_INT16, TK_INT32, 0, false);
    try std.testing.expect(coercibleCompatible(&map_reader, &map_writer));
    const map_bounded = testMapStruct(TK_INT16, TK_INT32, 4, false);
    try std.testing.expect(!coercibleCompatible(&map_bounded, &map_writer));

    // Nested collections are outside the v2 subset.
    var nested = seq_reader;
    nested.nodes[1] = .{ .kind = TI_PLAIN_SEQUENCE_SMALL, .element = 2 };
    nested.nodes[2] = .{ .kind = TK_INT16 };
    nested.node_count = 3;
    try std.testing.expect(!coercibleStruct(&nested));

    // Keyed collections must be identical, including bounds and element kind.
    const key_writer = testPrimitiveSequenceStruct(TK_CHAR8, 4, true);
    const key_reader = testPrimitiveSequenceStruct(TK_INT16, 4, true);
    try std.testing.expect(!coercibleCompatible(&key_reader, &key_writer));
    const same_key_reader = testPrimitiveSequenceStruct(TK_CHAR8, 4, true);
    try std.testing.expect(coercibleCompatible(&same_key_reader, &key_writer));
    const key_bound_mismatch = testPrimitiveSequenceStruct(TK_CHAR8, 8, true);
    try std.testing.expect(!coercibleCompatible(&key_bound_mismatch, &key_writer));

    // Flat primitives remain part of the v2 subset.
    const flat_writer = testPrimitiveStruct(&.{TK_INT8}, &.{});
    const flat_reader = testPrimitiveStruct(&.{TK_INT16}, &.{});
    try std.testing.expect(coercibleCompatible(&flat_reader, &flat_writer));
}

test "nested struct widening compatibility" {
    const InnerWriter = struct { value: i8 };
    const InnerReader = struct { value: i16 };
    const WriterT = struct { inner: InnerWriter, tag: u32 };
    const ReaderT = struct { inner: InnerReader, tag: u64 };

    var writer_set = buildTypeSet(WriterT, &.{}, "demo::NestedWriter").?;
    var reader_set = buildTypeSet(ReaderT, &.{}, "demo::NestedReader").?;
    const Key = struct { hash: [14]u8, length: i32, index: i32 };
    var objects = std.AutoHashMap(Key, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for (0..writer_set.count) |index| {
        try objects.put(.{
            .hash = writer_set.hashes[index],
            .length = writer_set.scc_length[index],
            .index = writer_set.scc_index[index],
        }, writer_set.minimal[index].slice());
    }
    for (0..reader_set.count) |index| {
        try objects.put(.{
            .hash = reader_set.hashes[index],
            .length = reader_set.scc_length[index],
            .index = reader_set.scc_index[index],
        }, reader_set.minimal[index].slice());
    }
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = struct {
        fn lookup(ctx: *anyopaque, hash: [14]u8, length: i32, index: i32) ?[]const u8 {
            const map: *const std.AutoHashMap(Key, []const u8) = @ptrCast(@alignCast(ctx));
            return map.get(.{ .hash = hash, .length = length, .index = index });
        }
    }.lookup };

    const reader = parseMinimalStruct(reader_set.rootMinimal()).?;
    const writer = parseMinimalStruct(writer_set.rootMinimal()).?;
    try std.testing.expect(nestedCoercibleCompatible(&reader, &writer, resolver, 0));
    try std.testing.expect(!nestedCoercibleCompatible(&writer, &reader, resolver, 0));

    // A nested enum is outside the v3 subset.
    const Color = enum { red, green };
    const EnumOuter = struct { color: Color };
    var enum_set = buildTypeSet(EnumOuter, &.{}, "demo::EnumOuter").?;
    const enum_outer = parseMinimalStruct(enum_set.rootMinimal()).?;
    try std.testing.expect(!nestedCoercibleStruct(&enum_outer, resolver, 0));

    // A keyed nested struct must be identical, not merely widenable.
    const KeyedWriter = struct {
        inner: InnerWriter,
        pub const xtypes_key_fields = &[_][]const u8{"inner"};
    };
    const KeyedReader = struct {
        inner: InnerReader,
        pub const xtypes_key_fields = &[_][]const u8{"inner"};
    };
    var keyed_writer_set = buildTypeSet(KeyedWriter, &.{"inner"}, "demo::KeyedNestedW").?;
    var keyed_reader_set = buildTypeSet(KeyedReader, &.{"inner"}, "demo::KeyedNestedR").?;
    for (0..keyed_writer_set.count) |index| {
        try objects.put(.{
            .hash = keyed_writer_set.hashes[index],
            .length = keyed_writer_set.scc_length[index],
            .index = keyed_writer_set.scc_index[index],
        }, keyed_writer_set.minimal[index].slice());
    }
    for (0..keyed_reader_set.count) |index| {
        try objects.put(.{
            .hash = keyed_reader_set.hashes[index],
            .length = keyed_reader_set.scc_length[index],
            .index = keyed_reader_set.scc_index[index],
        }, keyed_reader_set.minimal[index].slice());
    }
    const keyed_reader = parseMinimalStruct(keyed_reader_set.rootMinimal()).?;
    const keyed_writer = parseMinimalStruct(keyed_writer_set.rootMinimal()).?;
    try std.testing.expect(!nestedCoercibleCompatible(&keyed_reader, &keyed_writer, resolver, 0));
}

test "string widening compatibility" {
    const WriterT = struct { name: cdr.Str, value: i8 };
    const ReaderT = struct { name: cdr.Str, value: i16 };
    var writer_set = buildTypeSet(WriterT, &.{}, "demo::StringWriter").?;
    var reader_set = buildTypeSet(ReaderT, &.{}, "demo::StringReader").?;
    const writer = parseMinimalStruct(writer_set.rootMinimal()).?;
    const reader = parseMinimalStruct(reader_set.rootMinimal()).?;
    try std.testing.expect(!nestedCoercibleCompatible(&reader, &writer, null, 0));
    try std.testing.expect(stringCoercibleCompatible(&reader, &writer, null, 0));
    try std.testing.expect(!stringCoercibleCompatible(&writer, &reader, null, 0));

    const BoundedWriter = struct { name: cdr.BoundedStr(8), value: i8 };
    const BoundedReader = struct { name: cdr.BoundedStr(16), value: i16 };
    var bounded_writer_set = buildTypeSet(BoundedWriter, &.{}, "demo::BoundedStringWriter").?;
    var bounded_reader_set = buildTypeSet(BoundedReader, &.{}, "demo::BoundedStringReader").?;
    const bounded_writer = parseMinimalStruct(bounded_writer_set.rootMinimal()).?;
    const bounded_reader = parseMinimalStruct(bounded_reader_set.rootMinimal()).?;
    try std.testing.expect(stringCoercibleCompatible(&bounded_reader, &bounded_writer, null, 0));

    const NarrowReader = struct { name: cdr.BoundedStr(4), value: i16 };
    var narrow_reader_set = buildTypeSet(NarrowReader, &.{}, "demo::NarrowStringReader").?;
    const narrow_reader = parseMinimalStruct(narrow_reader_set.rootMinimal()).?;
    try std.testing.expect(!stringCoercibleCompatible(&narrow_reader, &bounded_writer, null, 0));

    // string8 and string16 are distinct.
    const WideWriter = struct { name: cdr.WStr, value: i8 };
    var wide_writer_set = buildTypeSet(WideWriter, &.{}, "demo::WideStringWriter").?;
    const wide_writer = parseMinimalStruct(wide_writer_set.rootMinimal()).?;
    try std.testing.expect(!stringCoercibleCompatible(&reader, &wide_writer, null, 0));

    // Keyed strings must be identical, including their bound.
    const KeyedWriter = struct {
        name: cdr.BoundedStr(8),
        value: i8,
        pub const xtypes_key_fields = &[_][]const u8{"name"};
    };
    const KeyedReader = struct {
        name: cdr.BoundedStr(16),
        value: i16,
        pub const xtypes_key_fields = &[_][]const u8{"name"};
    };
    var keyed_writer_set = buildTypeSet(KeyedWriter, &.{"name"}, "demo::KeyedStringWriter").?;
    var keyed_reader_set = buildTypeSet(KeyedReader, &.{"name"}, "demo::KeyedStringReader").?;
    const keyed_writer = parseMinimalStruct(keyed_writer_set.rootMinimal()).?;
    const keyed_reader = parseMinimalStruct(keyed_reader_set.rootMinimal()).?;
    try std.testing.expect(!stringCoercibleCompatible(&keyed_reader, &keyed_writer, null, 0));
}

test "enum widening compatibility" {
    const Color = enum(u32) { red, green, blue };
    const OtherColor = enum(u32) { red = 10, green = 11, blue = 12 };
    const WriterT = struct { color: Color, value: i8 };
    const ReaderT = struct { color: Color, value: i16 };
    const OtherReaderT = struct { color: OtherColor, value: i16 };
    var writer_set = buildTypeSet(WriterT, &.{}, "demo::EnumWriter").?;
    var reader_set = buildTypeSet(ReaderT, &.{}, "demo::EnumReader").?;
    var other_set = buildTypeSet(OtherReaderT, &.{}, "demo::OtherEnumReader").?;
    const Key = struct { hash: [14]u8, length: i32, index: i32 };
    var objects = std.AutoHashMap(Key, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for (0..writer_set.count) |index| {
        try objects.put(.{
            .hash = writer_set.hashes[index],
            .length = writer_set.scc_length[index],
            .index = writer_set.scc_index[index],
        }, writer_set.minimal[index].slice());
    }
    for (0..reader_set.count) |index| {
        try objects.put(.{
            .hash = reader_set.hashes[index],
            .length = reader_set.scc_length[index],
            .index = reader_set.scc_index[index],
        }, reader_set.minimal[index].slice());
    }
    for (0..other_set.count) |index| {
        try objects.put(.{
            .hash = other_set.hashes[index],
            .length = other_set.scc_length[index],
            .index = other_set.scc_index[index],
        }, other_set.minimal[index].slice());
    }
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = struct {
        fn lookup(ctx: *anyopaque, hash: [14]u8, length: i32, index: i32) ?[]const u8 {
            const map: *const std.AutoHashMap(Key, []const u8) = @ptrCast(@alignCast(ctx));
            return map.get(.{ .hash = hash, .length = length, .index = index });
        }
    }.lookup };
    const writer = parseMinimalStruct(writer_set.rootMinimal()).?;
    const reader = parseMinimalStruct(reader_set.rootMinimal()).?;
    const other = parseMinimalStruct(other_set.rootMinimal()).?;
    try std.testing.expect(!stringCoercibleCompatible(&reader, &writer, resolver, 0));
    try std.testing.expect(enumCoercibleCompatible(&reader, &writer, resolver, 0));
    try std.testing.expect(!enumCoercibleCompatible(&other, &writer, resolver, 0));
    try std.testing.expect(!enumCoercibleCompatible(&writer, &reader, resolver, 0));
}

test "primitive widening is opt-in for assignability" {
    const writer = testPrimitiveStruct(&.{TK_INT8}, &.{});
    const reader = testPrimitiveStruct(&.{TK_INT16}, &.{});
    try std.testing.expect(!assignable(&reader, &writer));
    try std.testing.expect(assignableWithOptions(&reader, &writer, .{ .allow_primitive_widening = true }));
    try std.testing.expect(!assignableWithOptions(&reader, &writer, .{
        .allow_primitive_widening = true,
        .prevent_type_widening = true,
    }));
}

test "final struct assignability compares member names" {
    const name_a = [4]u8{ 0xaa, 0xbb, 0xcc, 0xdd };
    const name_b = [4]u8{ 0x11, 0x22, 0x33, 0x44 };
    const reader = testStringStruct(0, name_a);
    const same = testStringStruct(0, name_a);
    const different = testStringStruct(0, name_b);
    try std.testing.expect(assignable(&reader, &same));
    try std.testing.expect(!assignable(&reader, &different));
}

test "nested struct assignability" {
    const reader_obj = buildTypeSet(NestedSample, &.{"id"}, "oracle::NestedSample").?;
    const writer_obj = buildTypeSet(NestedSample, &.{"id"}, "oracle::NestedSample").?;
    const r = parseMinimalStruct(reader_obj.rootMinimal()).?;
    const w = parseMinimalStruct(writer_obj.rootMinimal()).?;
    try std.testing.expect(assignable(&r, &w));
}

// CycloneDDS 0.10.5 idlc reference for:
//   module oracle {
//     @final enum Color { RED, GREEN, BLUE };
//     @final struct EnumSample { @key unsigned long id; Color color; };
//   };
const oracle_enum_info = [_]u8{
    0x90, 0x00, 0x00, 0x00, 0x01, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0xb0, 0xde, 0x84,
    0xe2, 0x79, 0x9c, 0x44, 0xa2, 0x4c, 0x5e, 0x4e, 0x1d, 0x0c, 0x7b, 0x00,
    0x45, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x75, 0x66, 0x92,
    0x10, 0x36, 0x28, 0x75, 0xed, 0xaf, 0xa6, 0x3f, 0x86, 0x6d, 0x05, 0x00,
    0x52, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x0b, 0xf6, 0x00,
    0xd8, 0xa9, 0xcf, 0x31, 0xf5, 0x14, 0x5e, 0xa3, 0x9f, 0xfb, 0x6a, 0x00,
    0x70, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x05, 0x16, 0xb9,
    0x6c, 0x0e, 0x18, 0x60, 0xa9, 0x73, 0xb3, 0xc4, 0xb0, 0x4b, 0xbd, 0x00,
    0x7f, 0x00, 0x00, 0x00,
};
const oracle_enum_sample_minimal = [_]u8{
    0x41, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x31, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x31, 0x00, 0x07, 0xb8,
    0x0b, 0xb7, 0x74, 0x00, 0x19, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0xf1, 0x75, 0x66, 0x92, 0x10, 0x36, 0x28, 0x75, 0xed, 0xaf,
    0xa6, 0x3f, 0x86, 0x6d, 0x05, 0x70, 0xdd, 0xa5, 0xdf,
};
const oracle_color_minimal = [_]u8{
    0x4e, 0x00, 0x00, 0x00, 0xf1, 0x40, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x20, 0x00, 0x00, 0x00, 0x3e, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x0e, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0xa2, 0xd9, 0x54, 0x7b, 0x00, 0x00, 0x0e, 0x00, 0x00, 0x00,
    0x06, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x9d, 0xe0,
    0xe5, 0xdd, 0x00, 0x00, 0x0e, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1b, 0x3e, 0x1e, 0xe9,
};

const EnumColor = enum(u32) { RED, GREEN, BLUE };
const EnumSample = struct { id: u32, color: EnumColor };

test "enum TypeObjects match the CycloneDDS reference" {
    var set = buildTypeSet(EnumSample, &.{"id"}, "oracle::EnumSample").?;
    try std.testing.expectEqual(@as(usize, 2), set.count);
    // Post-order: the enum dependency comes first.
    try std.testing.expectEqualSlices(u8, &oracle_color_minimal, set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_enum_sample_minimal, set.minimal[1].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0x75, 0x66, 0x92, 0x10, 0x36, 0x28, 0x75, 0xed, 0xaf, 0xa6, 0x3f, 0x86, 0x6d, 0x05 }, &set.hashes[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0xb0, 0xde, 0x84, 0xe2, 0x79, 0x9c, 0x44, 0xa2, 0x4c, 0x5e, 0x4e, 0x1d, 0x0c, 0x7b }, &set.hashes[1]);

    const info = typeInformationSet(&set);
    try std.testing.expectEqualSlices(u8, oracle_enum_info[4..76], info.slice()[4..76]);
    const parsed = parseTypeInformation(info.slice()).?;
    try std.testing.expectEqual(@as(u32, oracle_enum_sample_minimal.len), parsed.minimal_size);
}

// CycloneDDS 0.10.5 idlc reference for:
//   module oracle {
//     @final enum Selector { num, payload, text };
//     @final struct Payload { unsigned long value; };
//     @final union UnionSample switch (Selector) {
//       case num: unsigned long num;
//       case payload: Payload payload;
//       case text: string text;
//     };
//   };
const oracle_selector_min = [_]u8{
    0x4e, 0x00, 0x00, 0x00, 0xf1, 0x40, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x20, 0x00, 0x00, 0x00, 0x3e, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x0e, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x0f, 0xc3, 0xcf, 0xbc, 0x00, 0x00, 0x0e, 0x00, 0x00, 0x00,
    0x06, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x32, 0x1c,
    0x3c, 0xf4, 0x00, 0x00, 0x0e, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1c, 0xb2, 0x51, 0xec,
};

const oracle_payload_min = [_]u8{
    0x23, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x13, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07, 0x20,
    0x63, 0xc1, 0x60,
};

const oracle_union_min = [_]u8{
    0x80, 0x00, 0x00, 0x00, 0xf1, 0x52, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x11, 0x00, 0x00, 0x00, 0x11, 0x00, 0xf1, 0x0a, 0xc8, 0xc1, 0xc8, 0x50,
    0xb7, 0x85, 0xba, 0xff, 0x07, 0x27, 0x15, 0x47, 0x7a, 0x00, 0x00, 0x00,
    0x5c, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x0f, 0xc3, 0xcf, 0xbc, 0x24, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf1, 0x41, 0x1d, 0xa4, 0xbd, 0xc5,
    0xc2, 0x41, 0x02, 0xab, 0xf3, 0x94, 0x77, 0xef, 0x45, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x32, 0x1c, 0x3c, 0xf4,
    0x14, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x70, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x1c, 0xb2, 0x51, 0xec,
};

const oracle_union_complete = [_]u8{
    0xb7, 0x00, 0x00, 0x00, 0xf2, 0x52, 0x01, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x55, 0x6e, 0x69, 0x6f, 0x6e, 0x53, 0x61, 0x6d,
    0x70, 0x6c, 0x65, 0x00, 0x13, 0x00, 0x00, 0x00, 0x11, 0x00, 0xf2, 0xbe,
    0xd1, 0xf2, 0xcc, 0xfe, 0x76, 0x8d, 0x10, 0x92, 0x51, 0x30, 0xf7, 0x9a,
    0x20, 0x00, 0x00, 0x00, 0x77, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x1a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00,
    0x6e, 0x75, 0x6d, 0x00, 0x00, 0x00, 0x00, 0x00, 0x2e, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf2, 0x9e, 0x85, 0x75, 0x2d, 0x6d,
    0xeb, 0xaa, 0xb3, 0xf6, 0x41, 0x6f, 0x7f, 0xf8, 0x08, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00,
    0x70, 0x61, 0x79, 0x6c, 0x6f, 0x61, 0x64, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x1b, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x70, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00,
    0x74, 0x65, 0x78, 0x74, 0x00, 0x00, 0x00,
};

const oracle_union_info = [_]u8{
    0xc0, 0x00, 0x00, 0x00, 0x01, 0x10, 0x00, 0x40, 0x58, 0x00, 0x00, 0x00,
    0x54, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0xcd, 0x48, 0x4a,
    0x46, 0xfa, 0x7c, 0xa6, 0xef, 0x75, 0xc1, 0xf7, 0xe0, 0x2c, 0x93, 0x00,
    0x84, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x34, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x0a, 0xc8, 0xc1,
    0xc8, 0x50, 0xb7, 0x85, 0xba, 0xff, 0x07, 0x27, 0x15, 0x47, 0x7a, 0x00,
    0x52, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x41, 0x1d, 0xa4,
    0xbd, 0xc5, 0xc2, 0x41, 0x02, 0xab, 0xf3, 0x94, 0x77, 0xef, 0x45, 0x00,
    0x27, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x40, 0x58, 0x00, 0x00, 0x00,
    0x54, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x5a, 0x7d, 0x32,
    0x9c, 0xa6, 0xed, 0x7e, 0x1e, 0x77, 0x3d, 0xac, 0x08, 0xc6, 0x83, 0x00,
    0xbb, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x34, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0xbe, 0xd1, 0xf2,
    0xcc, 0xfe, 0x76, 0x8d, 0x10, 0x92, 0x51, 0x30, 0xf7, 0x9a, 0x20, 0x00,
    0x87, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x9e, 0x85, 0x75,
    0x2d, 0x6d, 0xeb, 0xaa, 0xb3, 0xf6, 0x41, 0x6f, 0x7f, 0xf8, 0x08, 0x00,
    0x44, 0x00, 0x00, 0x00,
};

const UnionSelector = enum(u32) { num, payload, text };
const UnionPayload = struct { value: u32 };
const UnionSample = union(UnionSelector) {
    num: u32,
    payload: UnionPayload,
    text: cdr.Str,
};

test "union TypeObjects match the CycloneDDS reference" {
    var set = buildTypeSet(UnionSample, &.{}, "oracle::UnionSample").?;
    try std.testing.expectEqual(@as(usize, 3), set.count);
    // Post-order: discriminator enum, then member dependencies, then the union.
    try std.testing.expectEqualSlices(u8, &oracle_selector_min, set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_payload_min, set.minimal[1].slice());
    try std.testing.expectEqualSlices(u8, &oracle_union_min, set.minimal[2].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0x0a, 0xc8, 0xc1, 0xc8, 0x50, 0xb7, 0x85, 0xba, 0xff, 0x07, 0x27, 0x15, 0x47, 0x7a }, &set.hashes[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0x41, 0x1d, 0xa4, 0xbd, 0xc5, 0xc2, 0x41, 0x02, 0xab, 0xf3, 0x94, 0x77, 0xef, 0x45 }, &set.hashes[1]);
    try std.testing.expectEqualSlices(u8, &.{ 0xcd, 0x48, 0x4a, 0x46, 0xfa, 0x7c, 0xa6, 0xef, 0x75, 0xc1, 0xf7, 0xe0, 0x2c, 0x93 }, &set.hashes[2]);

    // The complete union has the same shape as Cyclone's; only the two
    // complete dependency hashes differ because nested type names are
    // synthesized from Zig type names.
    try std.testing.expectEqual(oracle_union_complete.len, set.complete[2].slice().len);
    const complete = set.complete[2].slice();
    for (complete, 0..) |byte, i| {
        if (i >= 47 and i < 61) continue; // discriminator complete hash
        if (i >= 115 and i < 129) continue; // payload member complete hash
        try std.testing.expectEqual(oracle_union_complete[i], byte);
    }

    const info = typeInformationSet(&set);
    // Minimal section (root id, size, dependency ids and sizes) is
    // name-independent and must match the Cyclone reference exactly.
    try std.testing.expectEqualSlices(u8, oracle_union_info[4..96], info.slice()[4..96]);
    const parsed = parseTypeInformation(info.slice()).?;
    try std.testing.expectEqual(@as(u32, oracle_union_min.len), parsed.minimal_size);
}

// CycloneDDS 0.10.5 idlc reference for:
//   module oracle {
//     typedef unsigned long AliasSample;
//     @final struct AliasHolder { AliasSample value; };
//   };
const oracle_alias_min = [_]u8{
    0x0f, 0x00, 0x00, 0x00, 0xf1, 0x30, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07,
};
const oracle_alias_complete = [_]u8{
    0x2d, 0x00, 0x00, 0x00, 0xf2, 0x30, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x41, 0x6c, 0x69, 0x61, 0x73, 0x53, 0x61, 0x6d,
    0x70, 0x6c, 0x65, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07, 0x00,
    0x00,
};
const oracle_alias_holder_min = [_]u8{
    0x31, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x19, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf1, 0x6b,
    0x01, 0xd2, 0x0c, 0x3e, 0xfd, 0xfb, 0x7d, 0xc7, 0xa3, 0x6c, 0x9a, 0x79,
    0xcf, 0x20, 0x63, 0xc1, 0x60,
};
const oracle_alias_holder_complete = [_]u8{
    0x54, 0x00, 0x00, 0x00, 0xf2, 0x51, 0x01, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x41, 0x6c, 0x69, 0x61, 0x73, 0x48, 0x6f, 0x6c,
    0x64, 0x65, 0x72, 0x00, 0x2c, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x24, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf2, 0xa1,
    0x29, 0xbd, 0x89, 0xb7, 0x4c, 0x9f, 0x78, 0x08, 0x1c, 0xdc, 0xaa, 0xff,
    0x10, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x76, 0x61, 0x6c, 0x75,
    0x65, 0x00, 0x00, 0x00,
};
const oracle_alias_info = [_]u8{
    0x90, 0x00, 0x00, 0x00, 0x01, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x7e, 0x14,
    0x8b, 0x12, 0x97, 0xca, 0xff, 0x31, 0xdd, 0x71, 0x68, 0xfc, 0x9c, 0x00,
    0x35, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x6b, 0x01, 0xd2,
    0x0c, 0x3e, 0xfd, 0xfb, 0x7d, 0xc7, 0xa3, 0x6c, 0x9a, 0x79, 0xcf, 0x00,
    0x13, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x46, 0x3f, 0x3b,
    0x0d, 0x0a, 0x2d, 0xa6, 0x42, 0xbd, 0x7e, 0xdb, 0xc5, 0x0e, 0x9b, 0x00,
    0x58, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0xa1, 0x29, 0xbd,
    0x89, 0xb7, 0x4c, 0x9f, 0x78, 0x08, 0x1c, 0xdc, 0xaa, 0xff, 0x10, 0x00,
    0x31, 0x00, 0x00, 0x00,
};

const AliasU32 = Alias(u32, "oracle::AliasSample");
const AliasHolder = struct { value: AliasU32 };

test "alias TypeObjects match the CycloneDDS reference" {
    // Root alias.
    var root = buildTypeSet(AliasU32, &.{}, "oracle::AliasSample").?;
    try std.testing.expectEqual(@as(usize, 1), root.count);
    try std.testing.expectEqualSlices(u8, &oracle_alias_min, root.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_alias_complete, root.complete[0].slice());

    // Alias as a struct member: the struct references the alias type id.
    var set = buildTypeSet(AliasHolder, &.{}, "oracle::AliasHolder").?;
    try std.testing.expectEqual(@as(usize, 2), set.count);
    try std.testing.expectEqualSlices(u8, &oracle_alias_min, set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_alias_holder_min, set.minimal[1].slice());
    try std.testing.expectEqualSlices(u8, &oracle_alias_complete, set.complete[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_alias_holder_complete, set.complete[1].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0x6b, 0x01, 0xd2, 0x0c, 0x3e, 0xfd, 0xfb, 0x7d, 0xc7, 0xa3, 0x6c, 0x9a, 0x79, 0xcf }, &set.hashes[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0x51, 0x7e, 0x14, 0x8b, 0x12, 0x97, 0xca, 0xff, 0x31, 0xdd, 0x71, 0x68, 0xfc, 0x9c }, &set.hashes[1]);

    const info = typeInformationSet(&set);
    try std.testing.expectEqualSlices(u8, oracle_alias_info[4..72], info.slice()[4..72]);
    const parsed = parseTypeInformation(info.slice()).?;
    try std.testing.expectEqual(@as(u32, oracle_alias_holder_min.len), parsed.minimal_size);
}

// CycloneDDS 0.10.5 idlc reference for:
//   module oracle {
//     @bit_bound(16) bitmask Flags { read, write, exec };
//     @final struct BitsSample { Flags flags; };
//   };
const oracle_bitmask_min = [_]u8{
    0x40, 0x00, 0x00, 0x00, 0xf1, 0x41, 0x00, 0x00, 0x38, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00,
    0x28, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0xec, 0xae, 0x13, 0x11, 0x08, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0xef, 0xb2, 0xa6, 0x84, 0x08, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x52, 0xfb, 0x36, 0x79,
};
const oracle_bitmask_complete = [_]u8{
    0x6b, 0x00, 0x00, 0x00, 0xf2, 0x41, 0x00, 0x00, 0x63, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x16, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00,
    0x0e, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63, 0x6c, 0x65, 0x3a, 0x3a,
    0x46, 0x6c, 0x61, 0x67, 0x73, 0x00, 0x00, 0x00, 0x3f, 0x00, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x00, 0x0f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x05, 0x00, 0x00, 0x00, 0x72, 0x65, 0x61, 0x64, 0x00, 0x00, 0x00, 0x00,
    0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00,
    0x77, 0x72, 0x69, 0x74, 0x65, 0x00, 0x00, 0x00, 0x0f, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x65, 0x78, 0x65, 0x63,
    0x00, 0x00, 0x00,
};
const oracle_bits_sample_min = [_]u8{
    0x31, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x19, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf1, 0x22,
    0xf5, 0xa0, 0x1d, 0xf1, 0x5d, 0x12, 0xf6, 0xd4, 0x07, 0xcb, 0x1f, 0xaa,
    0x33, 0x4e, 0x58, 0x68, 0xd6,
};
const oracle_bits_sample_complete = [_]u8{
    0x54, 0x00, 0x00, 0x00, 0xf2, 0x51, 0x01, 0x00, 0x1b, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x13, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x42, 0x69, 0x74, 0x73, 0x53, 0x61, 0x6d, 0x70,
    0x6c, 0x65, 0x00, 0x00, 0x2c, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x24, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf2, 0xd3,
    0xc1, 0x1b, 0x8f, 0x69, 0xb6, 0x63, 0xdf, 0x42, 0x6a, 0x52, 0x5c, 0x8b,
    0x64, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x66, 0x6c, 0x61, 0x67,
    0x73, 0x00, 0x00, 0x00,
};
const oracle_bits_info = [_]u8{
    0x90, 0x00, 0x00, 0x00, 0x01, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0xcf, 0xb9, 0x04,
    0x7f, 0xe0, 0x6a, 0x46, 0xa8, 0xc8, 0x0b, 0x09, 0x25, 0x7b, 0x09, 0x00,
    0x35, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x22, 0xf5, 0xa0,
    0x1d, 0xf1, 0x5d, 0x12, 0xf6, 0xd4, 0x07, 0xcb, 0x1f, 0xaa, 0x33, 0x00,
    0x44, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x37, 0xee, 0xd8,
    0x60, 0xab, 0xe3, 0x88, 0x8c, 0x03, 0xe9, 0x46, 0x7d, 0xf2, 0x05, 0x00,
    0x58, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0xd3, 0xc1, 0x1b,
    0x8f, 0x69, 0xb6, 0x63, 0xdf, 0x42, 0x6a, 0x52, 0x5c, 0x8b, 0x64, 0x00,
    0x6f, 0x00, 0x00, 0x00,
};

const OracleFlags = packed struct(u16) {
    read: bool,
    write: bool,
    exec: bool,
    _reserved: u13,
};
const OracleBitsSample = struct { flags: OracleFlags };

test "bitmask TypeObjects match the CycloneDDS reference" {
    var root = buildTypeSet(OracleFlags, &.{}, "oracle::Flags").?;
    try std.testing.expectEqual(@as(usize, 1), root.count);
    try std.testing.expectEqualSlices(u8, &oracle_bitmask_min, root.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_bitmask_complete, root.complete[0].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0x22, 0xf5, 0xa0, 0x1d, 0xf1, 0x5d, 0x12, 0xf6, 0xd4, 0x07, 0xcb, 0x1f, 0xaa, 0x33 }, &root.hashes[0]);

    var set = buildTypeSet(OracleBitsSample, &.{}, "oracle::BitsSample").?;
    try std.testing.expectEqual(@as(usize, 2), set.count);
    try std.testing.expectEqualSlices(u8, &oracle_bitmask_min, set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_bits_sample_min, set.minimal[1].slice());
    // The complete struct differs only in the nested bitmask's complete hash,
    // because nested type names are synthesized from Zig type names.
    try std.testing.expectEqual(oracle_bits_sample_complete.len, set.complete[1].slice().len);
    const complete = set.complete[1].slice();
    for (complete, 0..) |byte, i| {
        if (i >= 59 and i < 73) continue; // nested complete bitmask hash
        try std.testing.expectEqual(oracle_bits_sample_complete[i], byte);
    }

    const info = typeInformationSet(&set);
    try std.testing.expectEqualSlices(u8, oracle_bits_info[4..72], info.slice()[4..72]);
    const parsed = parseTypeInformation(info.slice()).?;
    try std.testing.expectEqual(@as(u32, oracle_bits_sample_min.len), parsed.minimal_size);
}

// fastddsgen 2.1.4 reference for:
//   bitset MyBitset { bitfield<3> a; bitfield<1> b; bitfield<4>;
//                     bitfield<10> c; bitfield<12, short> d, e, f; };
const OracleBitset = struct {
    a: i8,
    b: bool,
    c: u16,
    d: i16,
    e: i16,
    f: i16,
    pub const xtypes_bitset_fields = .{
        .{ .name = "a", .bits = 3 },
        .{ .name = "b", .bits = 1 },
        .{ .name = "", .bits = 4 },
        .{ .name = "c", .bits = 10 },
        .{ .name = "d", .bits = 12 },
        .{ .name = "e", .bits = 12 },
        .{ .name = "f", .bits = 12 },
    };
};

test "nested bitset assignability resolves type objects" {
    const FullBitset = struct {
        a: i8,
        b: bool,
        c: u16,
        pub const xtypes_bitset_fields = .{
            .{ .name = "a", .bits = 3 },
            .{ .name = "b", .bits = 1 },
            .{ .name = "c", .bits = 10 },
        };
    };
    const ShortBitset = struct {
        a: i8,
        b: bool,
        pub const xtypes_bitset_fields = .{
            .{ .name = "a", .bits = 3 },
            .{ .name = "b", .bits = 1 },
        };
    };
    const Full = struct { seq: u32, flags: FullBitset };
    const Short = struct { seq: u32, flags: ShortBitset };

    var full_set = buildTypeSet(Full, &.{}, "oracle::Full").?;
    var short_set = buildTypeSet(Short, &.{}, "oracle::Short").?;
    var objects = std.AutoHashMap([14]u8, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for (0..full_set.count) |i| {
        try objects.put(full_set.hashes[i], full_set.minimal[i].slice());
    }
    for (0..short_set.count) |i| {
        try objects.put(short_set.hashes[i], short_set.minimal[i].slice());
    }

    const reader = parseMinimalStruct(short_set.rootMinimal()).?;
    const writer = parseMinimalStruct(full_set.rootMinimal()).?;
    try std.testing.expect(!assignable(&reader, &writer));
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = testTypeObjectLookup };
    try std.testing.expect(assignableWithResolver(&reader, &writer, .{}, resolver));
    try std.testing.expect(!assignableWithResolver(&writer, &reader, .{}, resolver));
}

fn testTypeObjectLookup(ctx: *anyopaque, hash: [14]u8, scc_length: i32, scc_index: i32) ?[]const u8 {
    _ = scc_length;
    _ = scc_index;
    const objects: *const std.AutoHashMap([14]u8, []const u8) = @ptrCast(@alignCast(ctx));
    return objects.get(hash);
}

test "enum and bitmask TypeObject parsers" {
    var enum_set = buildTypeSet(EnumSample, &.{}, "oracle::EnumSample").?;
    const parsed_enum = parseMinimalEnum(enum_set.minimal[0].slice()).?;
    try std.testing.expectEqual(IS_FINAL, parsed_enum.flags & IS_FINAL);
    try std.testing.expectEqual(@as(u16, 32), parsed_enum.bit_bound);
    try std.testing.expectEqual(@as(usize, 3), parsed_enum.count);
    try std.testing.expectEqual(@as(i32, 0), parsed_enum.literals[0].value);
    try std.testing.expectEqual(@as(i32, 1), parsed_enum.literals[1].value);
    try std.testing.expectEqual(@as(i32, 2), parsed_enum.literals[2].value);

    var bitmask_set = buildTypeSet(OracleFlags, &.{}, "oracle::Flags").?;
    const parsed_bitmask = parseMinimalBitmask(bitmask_set.rootMinimal()).?;
    try std.testing.expectEqual(@as(u16, 16), parsed_bitmask.bit_bound);
    try std.testing.expectEqual(@as(usize, 3), parsed_bitmask.count);
    try std.testing.expectEqual(@as(u16, 0), parsed_bitmask.flag_seq[0].position);
    try std.testing.expectEqual(@as(u16, 1), parsed_bitmask.flag_seq[1].position);
    try std.testing.expectEqual(@as(u16, 2), parsed_bitmask.flag_seq[2].position);
}

test "appendable enum TypeObject, CDR and recursive assignability" {
    const Color = enum(u32) { RED, GREEN, BLUE };
    const ShortColor = enum(u32) { RED, GREEN };
    const AppendableColor = AppendableEnum(Color, "oracle::AppendableColor");
    const AppendableShortColor = AppendableEnum(ShortColor, "oracle::AppendableShortColor");

    var color_set = buildTypeSet(AppendableColor, &.{}, "oracle::AppendableColor").?;
    try std.testing.expectEqual(@as(usize, 1), color_set.count);
    const parsed = parseMinimalEnum(color_set.rootMinimal()).?;
    try std.testing.expectEqual(IS_APPENDABLE, parsed.flags & (IS_FINAL | IS_APPENDABLE | IS_MUTABLE));
    try std.testing.expectEqual(@as(u16, 32), parsed.bit_bound);
    try std.testing.expectEqual(@as(usize, 3), parsed.count);
    try std.testing.expect(std.mem.indexOf(u8, color_set.rootComplete(), "oracle::AppendableColor") != null);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.init(std.testing.allocator, &buf, .little);
    try enc.write(AppendableColor{ .value = .GREEN });
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0 }, buf.items);
    var dec = cdr.Decoder.init(buf.items, .little);
    const decoded = try dec.read(AppendableColor);
    try std.testing.expectEqual(Color.GREEN, decoded.value);

    const Full = struct { id: u32, color: AppendableColor };
    const Short = struct { id: u32, color: AppendableShortColor };
    var full_set = buildTypeSet(Full, &.{}, "oracle::FullEnum").?;
    var short_set = buildTypeSet(Short, &.{}, "oracle::ShortEnum").?;
    var objects = std.AutoHashMap([14]u8, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for (0..full_set.count) |i| {
        try objects.put(full_set.hashes[i], full_set.minimal[i].slice());
    }
    for (0..short_set.count) |i| {
        try objects.put(short_set.hashes[i], short_set.minimal[i].slice());
    }
    const reader = parseMinimalStruct(short_set.rootMinimal()).?;
    const writer = parseMinimalStruct(full_set.rootMinimal()).?;
    try std.testing.expect(!assignable(&reader, &writer));
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = testTypeObjectLookup };
    try std.testing.expect(assignableWithResolver(&reader, &writer, .{}, resolver));
    try std.testing.expect(assignableWithResolver(&writer, &reader, .{}, resolver));
}

test "final enum assignability requires identical literals" {
    var reader = ParsedEnum{ .flags = IS_FINAL, .bit_bound = 32, .count = 2 };
    reader.literals[0] = .{ .value = 0, .flags = 0, .name_hash = nameHash("RED") };
    reader.literals[1] = .{ .value = 1, .flags = 0, .name_hash = nameHash("GREEN") };
    var writer = reader;
    try std.testing.expect(enumAssignableWithOptions(&reader, &writer, .{}));
    writer.literals[1].value = 2;
    try std.testing.expect(!enumAssignableWithOptions(&reader, &writer, .{}));
    writer = reader;
    writer.literals[1].name_hash = nameHash("GREEN2");
    try std.testing.expect(!enumAssignableWithOptions(&reader, &writer, .{}));
    try std.testing.expect(enumAssignableWithOptions(&reader, &writer, .{ .ignore_member_names = true }));
    writer = reader;
    writer.count = 3;
    writer.literals[2] = .{ .value = 2, .flags = 0, .name_hash = nameHash("BLUE") };
    try std.testing.expect(!enumAssignableWithOptions(&reader, &writer, .{}));
    try std.testing.expect(!enumAssignableWithOptions(&writer, &reader, .{}));
}

test "appendable enum assignability merges literals" {
    var reader = ParsedEnum{ .flags = IS_APPENDABLE, .bit_bound = 32, .count = 2 };
    reader.literals[0] = .{ .value = 0, .flags = 0, .name_hash = nameHash("RED") };
    reader.literals[1] = .{ .value = 1, .flags = 0, .name_hash = nameHash("GREEN") };
    var writer = ParsedEnum{ .flags = IS_APPENDABLE, .bit_bound = 32, .count = 3 };
    writer.literals[0] = .{ .value = 0, .flags = 0, .name_hash = nameHash("RED") };
    writer.literals[1] = .{ .value = 1, .flags = 0, .name_hash = nameHash("GREEN") };
    writer.literals[2] = .{ .value = 2, .flags = 0, .name_hash = nameHash("BLUE") };
    try std.testing.expect(enumAssignableWithOptions(&reader, &writer, .{}));
    try std.testing.expect(enumAssignableWithOptions(&writer, &reader, .{}));
    writer.literals[1].name_hash = nameHash("GREEN2");
    try std.testing.expect(!enumAssignableWithOptions(&reader, &writer, .{}));
    try std.testing.expect(enumAssignableWithOptions(&reader, &writer, .{ .ignore_member_names = true }));
}

test "nested bitmask assignability resolves type objects" {
    const ShortFlags = packed struct(u16) {
        read: bool,
        write: bool,
        _reserved: u14,
    };
    const NarrowFlags = packed struct(u8) {
        read: bool,
        write: bool,
        _reserved: u6,
    };
    const Full = struct { id: u32, flags: OracleFlags };
    const Short = struct { id: u32, flags: ShortFlags };
    const Narrow = struct { id: u32, flags: NarrowFlags };

    var full_set = buildTypeSet(Full, &.{}, "oracle::FullBits").?;
    var short_set = buildTypeSet(Short, &.{}, "oracle::ShortBits").?;
    var narrow_set = buildTypeSet(Narrow, &.{}, "oracle::NarrowBits").?;
    var objects = std.AutoHashMap([14]u8, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for ([_]*TypeSet{ &full_set, &short_set, &narrow_set }) |set| {
        for (0..set.count) |i| {
            try objects.put(set.hashes[i], set.minimal[i].slice());
        }
    }

    const reader = parseMinimalStruct(short_set.rootMinimal()).?;
    const writer = parseMinimalStruct(full_set.rootMinimal()).?;
    const narrow = parseMinimalStruct(narrow_set.rootMinimal()).?;
    try std.testing.expect(!assignable(&reader, &writer));
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = testTypeObjectLookup };
    try std.testing.expect(assignableWithResolver(&reader, &writer, .{}, resolver));
    // A reader with extra flags decodes the same integer; strict widening
    // rejects the differing flag set.
    try std.testing.expect(assignableWithResolver(&writer, &reader, .{}, resolver));
    try std.testing.expect(!assignableWithResolver(&writer, &reader, .{ .prevent_type_widening = true }, resolver));
    // A different bit bound changes the wire width and is not assignable.
    try std.testing.expect(!assignableWithResolver(&narrow, &writer, .{}, resolver));
}

test "union TypeObject parser and recursive assignability" {
    var union_set = buildTypeSet(UnionSample, &.{}, "oracle::UnionSample").?;
    const parsed = parseMinimalUnion(union_set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 3), parsed.count);
    try std.testing.expectEqual(@as(u32, 0), parsed.members[0].id);
    try std.testing.expectEqual(@as(usize, 1), parsed.members[0].label_count);
    try std.testing.expectEqual(@as(i32, 0), parsed.members[0].labels[0]);
    try std.testing.expectEqual(TK_UINT32, parsed.nodes[parsed.members[0].type_node].kind);
    try std.testing.expectEqual(TI_STRING8_SMALL, parsed.nodes[parsed.members[2].type_node].kind);
    try std.testing.expectEqual(EK_MINIMAL, parsed.nodes[parsed.disc_node].kind);

    const Color3 = enum(u32) { RED, GREEN, BLUE };
    const Color2 = enum(u32) { RED, GREEN };
    const AppendableColor3 = AppendableEnum(Color3, "oracle::AppendableColor3");
    const AppendableColor2 = AppendableEnum(Color2, "oracle::AppendableColor2");
    const Selector = enum(u32) { num, color };
    const FullUnion = union(Selector) { num: u32, color: AppendableColor3 };
    const ShortUnion = union(Selector) { num: u32, color: AppendableColor2 };
    const Selector16 = enum(u16) { num, color };
    const WideSelectorUnion = union(Selector16) { num: u32, color: AppendableColor3 };

    var full_set = buildTypeSet(FullUnion, &.{}, "oracle::FullUnion").?;
    var short_set = buildTypeSet(ShortUnion, &.{}, "oracle::ShortUnion").?;
    var wide_set = buildTypeSet(WideSelectorUnion, &.{}, "oracle::WideSelectorUnion").?;
    var objects = std.AutoHashMap([14]u8, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for ([_]*TypeSet{ &full_set, &short_set, &wide_set }) |set| {
        for (0..set.count) |i| {
            try objects.put(set.hashes[i], set.minimal[i].slice());
        }
    }
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = testTypeObjectLookup };

    const full = parseMinimalUnion(full_set.rootMinimal()).?;
    const short = parseMinimalUnion(short_set.rootMinimal()).?;
    const wide = parseMinimalUnion(wide_set.rootMinimal()).?;
    // The member types (appendable enums) differ but merge literal sets.
    try std.testing.expect(unionAssignableWithResolver(&short, &full, .{}, resolver, 0));
    try std.testing.expect(unionAssignableWithResolver(&full, &short, .{}, resolver, 0));
    // The discriminator wire width differs.
    try std.testing.expect(!unionAssignableWithResolver(&wide, &full, .{}, resolver, 0));

    // Member name consistency is checked independently of the labels.
    var name_reader = ParsedUnion{ .flags = IS_FINAL, .count = 1 };
    name_reader.nodes[0] = .{ .kind = TK_UINT32 };
    name_reader.node_count = 1;
    name_reader.disc_node = 0;
    name_reader.members[0] = .{
        .id = 0,
        .flags = 0,
        .type_node = 0,
        .labels = .{0} ** 16,
        .label_count = 1,
        .name_hash = nameHash("first"),
    };
    var name_writer = name_reader;
    name_writer.members[0].name_hash = nameHash("second");
    try std.testing.expect(!unionAssignableWithResolver(&name_reader, &name_writer, .{}, null, 0));
    try std.testing.expect(unionAssignableWithResolver(&name_reader, &name_writer, .{ .ignore_member_names = true }, null, 0));
}

test "tool union assignability scenario" {
    const Color = enum(u32) { RED, GREEN, BLUE };
    const ShortColor = enum(u32) { RED, GREEN };
    const AC3 = AppendableEnum(Color, "oracle::AppendableColor");
    const AC2 = AppendableEnum(ShortColor, "oracle::AppendableShortColor");
    const Selector = enum(u32) { num, color };
    const FullUnion = union(Selector) { num: u32, color: AC3 };
    const ShortUnion = union(Selector) { num: u32, color: AC2 };

    var full_set = buildTypeSet(FullUnion, &.{}, "oracle::FullUnion").?;
    var short_set = buildTypeSet(ShortUnion, &.{}, "oracle::ShortUnion").?;
    var objects = std.AutoHashMap([14]u8, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for (0..full_set.count) |i| {
        try objects.put(full_set.hashes[i], full_set.minimal[i].slice());
    }
    for (0..short_set.count) |i| {
        try objects.put(short_set.hashes[i], short_set.minimal[i].slice());
    }
    const full = parseMinimalUnion(full_set.rootMinimal()).?;
    const short = parseMinimalUnion(short_set.rootMinimal()).?;
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = testTypeObjectLookup };
    try std.testing.expect(unionAssignableWithResolver(&short, &full, .{}, resolver, 0));
}

test "multi-dimensional array TypeIdentifier" {
    const Matrix = struct { id: u32, values: [2][3]u32 };
    var set = buildTypeSet(Matrix, &.{}, "oracle::Matrix").?;
    try std.testing.expectEqual(@as(usize, 1), set.count);
    const info = parseMinimalStruct(set.rootMinimal()).?;
    const node = info.nodes[info.members[1].type_node];
    try std.testing.expectEqual(TI_PLAIN_ARRAY_SMALL, node.kind);
    try std.testing.expectEqual(@as(u8, 2), node.bound_count);
    try std.testing.expectEqual(@as(u32, 2), node.bounds[0]);
    try std.testing.expectEqual(@as(u32, 3), node.bounds[1]);
    try std.testing.expectEqual(TK_UINT32, info.nodes[node.element.?].kind);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.init(std.testing.allocator, &buf, .little);
    const matrix = [2][3]u32{ .{ 1, 2, 3 }, .{ 4, 5, 6 } };
    try enc.write(matrix);
    try std.testing.expectEqualSlices(u8, &.{
        1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0,
        4, 0, 0, 0, 5, 0, 0, 0, 6, 0, 0, 0,
    }, buf.items);
    var dec = cdr.Decoder.init(buf.items, .little);
    const decoded = try dec.read([2][3]u32);
    try std.testing.expectEqual(matrix, decoded);

    const Matrix2 = struct { id: u32, values: [2][4]u32 };
    var set2 = buildTypeSet(Matrix2, &.{}, "oracle::Matrix2").?;
    var objects = std.AutoHashMap([14]u8, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    try objects.put(set.hashes[0], set.minimal[0].slice());
    try objects.put(set2.hashes[0], set2.minimal[0].slice());
    const reader = parseMinimalStruct(set.rootMinimal()).?;
    const writer = parseMinimalStruct(set2.rootMinimal()).?;
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = testTypeObjectLookup };
    try std.testing.expect(!assignableWithResolver(&reader, &writer, .{}, resolver));
}

test "map TypeIdentifier and bound assignability" {
    const AttrMap = Map(cdr.Str, u32, 0);
    const BoundedMap = Map(cdr.Str, u32, 8);
    const UnboundedSample = struct { id: u32, attrs: AttrMap };
    const BoundedSample = struct { id: u32, attrs: BoundedMap };

    var unbounded_set = buildTypeSet(UnboundedSample, &.{}, "oracle::UnboundedMap").?;
    var bounded_set = buildTypeSet(BoundedSample, &.{}, "oracle::BoundedMap").?;
    // Maps are plain collections: only the root struct is registered.
    try std.testing.expectEqual(@as(usize, 1), unbounded_set.count);
    try std.testing.expectEqual(@as(usize, 1), bounded_set.count);

    const info = parseMinimalStruct(unbounded_set.rootMinimal()).?;
    const node = info.nodes[info.members[1].type_node];
    try std.testing.expectEqual(TI_PLAIN_MAP_SMALL, node.kind);
    try std.testing.expectEqual(@as(u32, 0), node.bound);
    try std.testing.expectEqual(TI_STRING8_SMALL, info.nodes[node.key.?].kind);
    try std.testing.expectEqual(TK_UINT32, info.nodes[node.element.?].kind);

    var objects = std.AutoHashMap([14]u8, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    try objects.put(unbounded_set.hashes[0], unbounded_set.minimal[0].slice());
    try objects.put(bounded_set.hashes[0], bounded_set.minimal[0].slice());
    const unbounded_root = parseMinimalStruct(unbounded_set.rootMinimal()).?;
    const bounded_root = parseMinimalStruct(bounded_set.rootMinimal()).?;
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = testTypeObjectLookup };
    try std.testing.expect(assignableWithResolver(&unbounded_root, &bounded_root, .{}, resolver));
    try std.testing.expect(assignableWithResolver(&bounded_root, &unbounded_root, .{}, resolver));
    const strict = AssignabilityOptions{ .ignore_sequence_bounds = false };
    try std.testing.expect(assignableWithResolver(&unbounded_root, &bounded_root, strict, resolver));
    try std.testing.expect(!assignableWithResolver(&bounded_root, &unbounded_root, strict, resolver));
}

test "bitset TypeObjects and assignability" {
    var set = buildTypeSet(OracleBitset, &.{}, "oracle::MyBitset").?;
    try std.testing.expectEqual(@as(usize, 1), set.count);

    const parsed = parseMinimalBitset(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 6), parsed.count);
    try std.testing.expectEqual(@as(u16, 0), parsed.fields[0].position);
    try std.testing.expectEqual(@as(u8, 3), parsed.fields[0].bits);
    try std.testing.expectEqual(TK_CHAR8, parsed.fields[0].holder);
    try std.testing.expectEqual(@as(u16, 3), parsed.fields[1].position);
    try std.testing.expectEqual(@as(u8, 1), parsed.fields[1].bits);
    try std.testing.expectEqual(TK_BOOLEAN, parsed.fields[1].holder);
    try std.testing.expectEqual(@as(u16, 8), parsed.fields[2].position);
    try std.testing.expectEqual(@as(u8, 10), parsed.fields[2].bits);
    try std.testing.expectEqual(TK_UINT16, parsed.fields[2].holder);
    try std.testing.expectEqual(@as(u16, 18), parsed.fields[3].position);
    try std.testing.expectEqual(@as(u8, 12), parsed.fields[3].bits);
    try std.testing.expectEqual(TK_INT16, parsed.fields[3].holder);
    try std.testing.expectEqual(@as(u16, 30), parsed.fields[4].position);
    try std.testing.expectEqual(@as(u16, 42), parsed.fields[5].position);

    try std.testing.expect(std.mem.indexOf(u8, set.rootComplete(), "oracle::MyBitset") != null);
    try std.testing.expect(std.mem.indexOf(u8, set.rootComplete(), "f") != null);

    const info = typeInformationSet(&set);
    const parsed_info = parseTypeInformation(info.slice()).?;
    try std.testing.expectEqual(@as(u32, @intCast(set.rootMinimal().len)), parsed_info.minimal_size);

    // A bitset nested in a struct is registered as a dependency.
    const BitsetHolder = struct { flags: OracleBitset };
    var holder = buildTypeSet(BitsetHolder, &.{}, "oracle::Holder").?;
    try std.testing.expectEqual(@as(usize, 2), holder.count);
    try std.testing.expectEqualSlices(u8, set.rootMinimal(), holder.minimal[0].slice());

    // A reader with a prefix of the writer's fields is assignable; a reader
    // that expects fields the writer does not send is only rejected when type
    // widening is prevented.
    const Fewer = struct {
        a: i8,
        b: bool,
        pub const xtypes_bitset_fields = .{
            .{ .name = "a", .bits = 3 },
            .{ .name = "b", .bits = 1 },
        };
    };
    var fewer_set = buildTypeSet(Fewer, &.{}, "oracle::Fewer").?;
    const reader = parseMinimalBitset(fewer_set.rootMinimal()).?;
    const writer = parseMinimalBitset(set.rootMinimal()).?;
    try std.testing.expect(bitsetAssignable(&reader, &writer));
    try std.testing.expect(!bitsetAssignableWithOptions(&reader, &writer, .{ .prevent_type_widening = true }));
    try std.testing.expect(!bitsetAssignableWithOptions(&writer, &reader, .{ .prevent_type_widening = true }));

    const Renamed = struct {
        a: i8,
        b: bool,
        c: u16,
        d: i16,
        e: i16,
        g: i16,
        pub const xtypes_bitset_fields = .{
            .{ .name = "a", .bits = 3 },
            .{ .name = "b", .bits = 1 },
            .{ .name = "", .bits = 4 },
            .{ .name = "c", .bits = 10 },
            .{ .name = "d", .bits = 12 },
            .{ .name = "e", .bits = 12 },
            .{ .name = "g", .bits = 12 },
        };
    };
    var renamed_set = buildTypeSet(Renamed, &.{}, "oracle::Renamed").?;
    const renamed = parseMinimalBitset(renamed_set.rootMinimal()).?;
    try std.testing.expect(!bitsetAssignable(&writer, &renamed));
    try std.testing.expect(bitsetAssignableWithOptions(&writer, &renamed, .{ .ignore_member_names = true }));
}

// CycloneDDS 0.10.5 idlc reference for:
//   module oracle {
//     @appendable struct AppendableSample { unsigned long id; unsigned long value; };
//     @final struct Holder { AppendableSample inner; };
//   };
const oracle_appendable_min = [_]u8{
    0x33, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x02, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x23, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07, 0xb8,
    0x0b, 0xb7, 0x74, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0x20, 0x63, 0xc1, 0x60,
};
const oracle_appendable_complete = [_]u8{
    0x64, 0x00, 0x00, 0x00, 0xf2, 0x51, 0x02, 0x00, 0x21, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x19, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x41, 0x70, 0x70, 0x65, 0x6e, 0x64, 0x61, 0x62,
    0x6c, 0x65, 0x53, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0x00, 0x00, 0x00, 0x00,
    0x34, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x11, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x69, 0x64, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07, 0x00, 0x06, 0x00, 0x00, 0x00,
    0x76, 0x61, 0x6c, 0x75, 0x65, 0x00, 0x00, 0x00,
};
const oracle_holder_min = [_]u8{
    0x31, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x19, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf1, 0x98,
    0x0f, 0x95, 0x67, 0xb6, 0xbe, 0xfd, 0x38, 0xfc, 0x2c, 0x10, 0x12, 0x7e,
    0x42, 0xea, 0x97, 0x58, 0x6b,
};
const oracle_holder_complete = [_]u8{
    0x50, 0x00, 0x00, 0x00, 0xf2, 0x51, 0x01, 0x00, 0x17, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x0f, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x48, 0x6f, 0x6c, 0x64, 0x65, 0x72, 0x00, 0x00,
    0x2c, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x24, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf2, 0x9a, 0x45, 0x5a, 0x98, 0xff,
    0xc2, 0x26, 0xe0, 0x17, 0x80, 0xcc, 0xb3, 0x16, 0x15, 0x00, 0x00, 0x00,
    0x06, 0x00, 0x00, 0x00, 0x69, 0x6e, 0x6e, 0x65, 0x72, 0x00, 0x00, 0x00,
};
const oracle_holder_info = [_]u8{
    0x90, 0x00, 0x00, 0x00, 0x01, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0xf8, 0xf8, 0xe3,
    0x2e, 0x13, 0xa9, 0xb4, 0x76, 0x62, 0x83, 0x3d, 0x6e, 0x7a, 0xeb, 0x00,
    0x35, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x98, 0x0f, 0x95,
    0x67, 0xb6, 0xbe, 0xfd, 0x38, 0xfc, 0x2c, 0x10, 0x12, 0x7e, 0x42, 0x00,
    0x37, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0xb6, 0x46, 0x24,
    0x08, 0xa8, 0x0b, 0xf3, 0x3a, 0xa1, 0x69, 0x3b, 0xf2, 0x69, 0x64, 0x00,
    0x54, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x9a, 0x45, 0x5a,
    0x98, 0xff, 0xc2, 0x26, 0xe0, 0x17, 0x80, 0xcc, 0xb3, 0x16, 0x15, 0x00,
    0x68, 0x00, 0x00, 0x00,
};

const AppendableInner = struct { id: u32, value: u32 };
const AppendableSample = AppendableNamed(AppendableInner, "oracle::AppendableSample");
const AppendableHolder = struct { inner: AppendableSample };

test "appendable TypeObjects match the CycloneDDS reference" {
    var root = buildTypeSet(AppendableSample, &.{}, "oracle::AppendableSample").?;
    try std.testing.expectEqual(@as(usize, 1), root.count);
    try std.testing.expectEqualSlices(u8, &oracle_appendable_min, root.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_appendable_complete, root.complete[0].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0x98, 0x0f, 0x95, 0x67, 0xb6, 0xbe, 0xfd, 0x38, 0xfc, 0x2c, 0x10, 0x12, 0x7e, 0x42 }, &root.hashes[0]);

    var set = buildTypeSet(AppendableHolder, &.{}, "oracle::Holder").?;
    try std.testing.expectEqual(@as(usize, 2), set.count);
    try std.testing.expectEqualSlices(u8, &oracle_appendable_min, set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_holder_min, set.minimal[1].slice());
    try std.testing.expectEqualSlices(u8, &oracle_appendable_complete, set.complete[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_holder_complete, set.complete[1].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0xf8, 0xf8, 0xe3, 0x2e, 0x13, 0xa9, 0xb4, 0x76, 0x62, 0x83, 0x3d, 0x6e, 0x7a, 0xeb }, &set.hashes[1]);

    const info = typeInformationSet(&set);
    try std.testing.expectEqualSlices(u8, oracle_holder_info[4..72], info.slice()[4..72]);
    const parsed = parseTypeInformation(info.slice()).?;
    try std.testing.expectEqual(@as(u32, oracle_holder_min.len), parsed.minimal_size);
}

// CycloneDDS 0.10.5 idlc reference for:
//   module oracle {
//     @mutable struct MutableSample { unsigned long id; unsigned long value; };
//     @final struct Holder { MutableSample inner; };
//   };
const oracle_mutable_min = [_]u8{
    0x33, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x23, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07, 0xb8,
    0x0b, 0xb7, 0x74, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0x20, 0x63, 0xc1, 0x60,
};
const oracle_mutable_complete = [_]u8{
    0x60, 0x00, 0x00, 0x00, 0xf2, 0x51, 0x04, 0x00, 0x1e, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x16, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x4d, 0x75, 0x74, 0x61, 0x62, 0x6c, 0x65, 0x53,
    0x61, 0x6d, 0x70, 0x6c, 0x65, 0x00, 0x00, 0x00, 0x34, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x11, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0x00, 0x03, 0x00, 0x00, 0x00, 0x69, 0x64, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0x00, 0x06, 0x00, 0x00, 0x00, 0x76, 0x61, 0x6c, 0x75,
    0x65, 0x00, 0x00, 0x00,
};
const oracle_mut_holder_min = [_]u8{
    0x31, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x19, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf1, 0x35,
    0xc4, 0xff, 0xed, 0x4d, 0x8d, 0xac, 0x28, 0x60, 0x64, 0x36, 0x8a, 0x01,
    0x1b, 0xea, 0x97, 0x58, 0x6b,
};
const oracle_mut_holder_complete = [_]u8{
    0x50, 0x00, 0x00, 0x00, 0xf2, 0x51, 0x01, 0x00, 0x17, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x0f, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x48, 0x6f, 0x6c, 0x64, 0x65, 0x72, 0x00, 0x00,
    0x2c, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x24, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf2, 0x0c, 0x86, 0x00, 0x30, 0xc2,
    0xb1, 0xb3, 0xb5, 0xd8, 0xbd, 0x13, 0x16, 0x3c, 0x58, 0x00, 0x00, 0x00,
    0x06, 0x00, 0x00, 0x00, 0x69, 0x6e, 0x6e, 0x65, 0x72, 0x00, 0x00, 0x00,
};
const oracle_mut_holder_info = [_]u8{
    0x90, 0x00, 0x00, 0x00, 0x01, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x0c, 0xdb, 0xd8,
    0xf5, 0xa6, 0x21, 0x0a, 0xcd, 0xf6, 0xb2, 0x39, 0x97, 0x0d, 0xdf, 0x00,
    0x35, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf1, 0x35, 0xc4, 0xff,
    0xed, 0x4d, 0x8d, 0xac, 0x28, 0x60, 0x64, 0x36, 0x8a, 0x01, 0x1b, 0x00,
    0x37, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x40, 0x40, 0x00, 0x00, 0x00,
    0x3c, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x99, 0x2b, 0xb9,
    0xad, 0xd4, 0x24, 0xd3, 0xcc, 0x65, 0xd0, 0x46, 0x44, 0x29, 0x52, 0x00,
    0x54, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1c, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0xf2, 0x0c, 0x86, 0x00,
    0x30, 0xc2, 0xb1, 0xb3, 0xb5, 0xd8, 0xbd, 0x13, 0x16, 0x3c, 0x58, 0x00,
    0x64, 0x00, 0x00, 0x00,
};

const MutableInner = struct { id: u32, value: u32 };
const MutableSample = MutableNamed(MutableInner, "oracle::MutableSample");
const MutableHolder = struct { inner: MutableSample };

test "mutable TypeObjects match the CycloneDDS reference" {
    var root = buildTypeSet(MutableSample, &.{}, "oracle::MutableSample").?;
    try std.testing.expectEqual(@as(usize, 1), root.count);
    try std.testing.expectEqualSlices(u8, &oracle_mutable_min, root.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_mutable_complete, root.complete[0].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0x35, 0xc4, 0xff, 0xed, 0x4d, 0x8d, 0xac, 0x28, 0x60, 0x64, 0x36, 0x8a, 0x01, 0x1b }, &root.hashes[0]);

    var set = buildTypeSet(MutableHolder, &.{}, "oracle::Holder").?;
    try std.testing.expectEqual(@as(usize, 2), set.count);
    try std.testing.expectEqualSlices(u8, &oracle_mutable_min, set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_mut_holder_min, set.minimal[1].slice());
    try std.testing.expectEqualSlices(u8, &oracle_mutable_complete, set.complete[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_mut_holder_complete, set.complete[1].slice());

    const info = typeInformationSet(&set);
    try std.testing.expectEqualSlices(u8, oracle_mut_holder_info[4..72], info.slice()[4..72]);
    const parsed = parseTypeInformation(info.slice()).?;
    try std.testing.expectEqual(@as(u32, oracle_mut_holder_min.len), parsed.minimal_size);
}

// CycloneDDS 0.10.5 idlc reference for:
//   module oracle {
//     @final struct OptionalSample {
//       @optional unsigned long maybe;
//       unsigned long always;
//     };
//   };
const oracle_optional_min = [_]u8{
    0x33, 0x00, 0x00, 0x00, 0xf1, 0x51, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x23, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x09, 0x00, 0x07, 0x7e,
    0x7a, 0xac, 0x93, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0xf9, 0xf9, 0x0e, 0xea,
};
const oracle_optional_complete = [_]u8{
    0x61, 0x00, 0x00, 0x00, 0xf2, 0x51, 0x01, 0x00, 0x1f, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x17, 0x00, 0x00, 0x00, 0x6f, 0x72, 0x61, 0x63,
    0x6c, 0x65, 0x3a, 0x3a, 0x4f, 0x70, 0x74, 0x69, 0x6f, 0x6e, 0x61, 0x6c,
    0x53, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0x00, 0x00, 0x35, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x09, 0x00, 0x07, 0x00, 0x06, 0x00, 0x00, 0x00, 0x6d, 0x61, 0x79, 0x62,
    0x65, 0x00, 0x00, 0x00, 0x15, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x07, 0x00, 0x07, 0x00, 0x00, 0x00, 0x61, 0x6c, 0x77, 0x61,
    0x79, 0x73, 0x00, 0x00, 0x00,
};

const OptionalSample = struct { maybe: ?u32, always: u32 };

test "optional member TypeObjects match the CycloneDDS reference" {
    var set = buildTypeSet(OptionalSample, &.{}, "oracle::OptionalSample").?;
    try std.testing.expectEqual(@as(usize, 1), set.count);
    try std.testing.expectEqualSlices(u8, &oracle_optional_min, set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &oracle_optional_complete, set.complete[0].slice());
    try std.testing.expectEqualSlices(u8, &.{ 0xdf, 0x43, 0xa6, 0xa9, 0x64, 0xc5, 0x23, 0x32, 0x5a, 0x4a, 0x99, 0x6a, 0x55, 0x27 }, &set.hashes[0]);
}

test "wide character TypeObjects use TK_CHAR16 and TI_STRING16" {
    const WideSample = struct { code: cdr.WChar, text: cdr.WStr };
    var set = buildTypeSet(WideSample, &.{}, "ddsz::WideSample").?;
    try std.testing.expectEqual(@as(usize, 1), set.count);
    const parsed = parseMinimalStruct(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 2), parsed.count);
    try std.testing.expectEqual(TK_CHAR16, parsed.nodes[parsed.members[0].type_node].kind);
    try std.testing.expectEqual(TI_STRING16_SMALL, parsed.nodes[parsed.members[1].type_node].kind);
    try std.testing.expectEqual(@as(u32, 0), parsed.nodes[parsed.members[1].type_node].bound);
}

test "wide and narrow string types are not assignable" {
    const Wide = struct { text: cdr.WStr };
    const Narrow = struct { text: cdr.Str };
    var wide_set = buildTypeSet(Wide, &.{}, "ddsz::Wide").?;
    var narrow_set = buildTypeSet(Narrow, &.{}, "ddsz::Narrow").?;
    const wide = parseMinimalStruct(wide_set.rootMinimal()).?;
    const narrow = parseMinimalStruct(narrow_set.rootMinimal()).?;
    try std.testing.expect(!assignable(&wide, &narrow));
    try std.testing.expect(!assignable(&narrow, &wide));
}

test "long double TypeObjects use TK_FLOAT128" {
    const WideFloat = struct { value: f128 };
    var set = buildTypeSet(WideFloat, &.{}, "ddsz::WideFloat").?;
    const parsed = parseMinimalStruct(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 1), parsed.count);
    try std.testing.expectEqual(TK_FLOAT128, parsed.nodes[parsed.members[0].type_node].kind);
}

test "float128 and float64 are not assignable" {
    const Wide = struct { value: f128 };
    const Narrow = struct { value: f64 };
    var wide_set = buildTypeSet(Wide, &.{}, "ddsz::WideFloat").?;
    var narrow_set = buildTypeSet(Narrow, &.{}, "ddsz::NarrowFloat").?;
    const wide = parseMinimalStruct(wide_set.rootMinimal()).?;
    const narrow = parseMinimalStruct(narrow_set.rootMinimal()).?;
    try std.testing.expect(!assignable(&wide, &narrow));
    try std.testing.expect(!assignable(&narrow, &wide));
}

const MutualA = struct { b: []const MutualB };
const MutualB = struct { a: []const MutualA };

const RecursiveAssignV1Inner = struct { id: u32, children: []const RecursiveAssignV1 };
const RecursiveAssignV1 = AppendableNamed(RecursiveAssignV1Inner, "demo::RecursiveNode");
const RecursiveAssignV2Inner = struct { id: u32, children: []const RecursiveAssignV2, name: cdr.Str };
const RecursiveAssignV2 = AppendableNamed(RecursiveAssignV2Inner, "demo::RecursiveNode");

test "recursive appendable types are assignable through SCC coinduction" {
    const Key = struct { hash: [14]u8, length: i32, index: i32 };
    var v1_set = buildTypeSet(RecursiveAssignV1, &.{}, "demo::RecursiveNode").?;
    var v2_set = buildTypeSet(RecursiveAssignV2, &.{}, "demo::RecursiveNode").?;
    var objects = std.AutoHashMap(Key, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for (0..v1_set.count) |index| {
        try objects.put(.{
            .hash = v1_set.hashes[index],
            .length = v1_set.scc_length[index],
            .index = v1_set.scc_index[index],
        }, v1_set.minimal[index].slice());
    }
    for (0..v2_set.count) |index| {
        try objects.put(.{
            .hash = v2_set.hashes[index],
            .length = v2_set.scc_length[index],
            .index = v2_set.scc_index[index],
        }, v2_set.minimal[index].slice());
    }
    const reader = parseMinimalStruct(v1_set.rootMinimal()).?;
    const writer = parseMinimalStruct(v2_set.rootMinimal()).?;
    const resolver = TypeObjectResolver{ .ctx = &objects, .lookup = struct {
        fn lookup(ctx: *anyopaque, hash: [14]u8, length: i32, index: i32) ?[]const u8 {
            const map: *const std.AutoHashMap(Key, []const u8) = @ptrCast(@alignCast(ctx));
            return map.get(.{ .hash = hash, .length = length, .index = index });
        }
    }.lookup };
    // Appendable V1 reader accepts a V2 writer with an extra trailing member,
    // including the recursive child reference.
    try std.testing.expect(assignableWithResolver(&reader, &writer, .{}, resolver));
    // The reverse direction adds `name` to the reader; it is absent from the
    // writer and decodes to its default (an empty string).
    try std.testing.expect(assignableWithResolver(&writer, &reader, .{}, resolver));
}

test "appendable and mutable custom unions round trip with DHEADER/EMHEADER" {
    const Payload = union(enum) {
        a: i32,
        b: cdr.Str,
    };
    const AppendableUnionType = struct {
        pub const xtypes_union = UnionInfo{
            .discriminator = i32,
            .extensibility = .appendable,
            .name = "oracle::AppendableUnion",
            .cases = &.{
                .{ .field = "a", .labels = &.{1} },
                .{ .field = "b", .is_default = true },
            },
        };
        discriminator: i32,
        payload: Payload,
    };
    const MutableUnionType = struct {
        pub const xtypes_union = UnionInfo{
            .discriminator = i32,
            .extensibility = .mutable,
            .name = "oracle::MutableUnion",
            .cases = &.{
                .{ .field = "a", .labels = &.{1} },
                .{ .field = "b", .is_default = true },
            },
        };
        discriminator: i32,
        payload: Payload,
    };

    var appendable_buf: std.ArrayList(u8) = .empty;
    defer appendable_buf.deinit(std.testing.allocator);
    var appendable_enc = cdr.Encoder.initWithVersion(std.testing.allocator, &appendable_buf, .little, .v2);
    try appendable_enc.write(AppendableUnionType{ .discriminator = 1, .payload = .{ .a = 7 } });
    try std.testing.expectEqualSlices(u8, &.{
        8, 0, 0, 0,
        1, 0, 0, 0,
        7, 0, 0, 0,
    }, appendable_buf.items);
    var appendable_dec = cdr.Decoder.initWithVersion(appendable_buf.items, .little, .v2);
    const appendable_value = try appendable_dec.read(AppendableUnionType);
    try std.testing.expectEqual(@as(i32, 1), appendable_value.discriminator);
    try std.testing.expectEqual(@as(i32, 7), appendable_value.payload.a);

    var mutable_buf: std.ArrayList(u8) = .empty;
    defer mutable_buf.deinit(std.testing.allocator);
    var mutable_enc = cdr.Encoder.initWithVersion(std.testing.allocator, &mutable_buf, .little, .v2);
    try mutable_enc.write(MutableUnionType{ .discriminator = 1, .payload = .{ .a = 7 } });
    try std.testing.expectEqualSlices(u8, &.{
        16, 0, 0, 0,
        0,  0, 0, 160,
        1,  0, 0, 0,
        0,  0, 0, 32,
        7,  0, 0, 0,
    }, mutable_buf.items);
    var mutable_dec = cdr.Decoder.initWithVersion(mutable_buf.items, .little, .v2);
    const mutable_value = try mutable_dec.read(MutableUnionType);
    try std.testing.expectEqual(@as(i32, 1), mutable_value.discriminator);
    try std.testing.expectEqual(@as(i32, 7), mutable_value.payload.a);

    var default_buf: std.ArrayList(u8) = .empty;
    defer default_buf.deinit(std.testing.allocator);
    var default_enc = cdr.Encoder.initWithVersion(std.testing.allocator, &default_buf, .little, .v2);
    try default_enc.write(MutableUnionType{ .discriminator = 99, .payload = .{ .b = .{ .value = "x" } } });
    var default_dec = cdr.Decoder.initWithVersion(default_buf.items, .little, .v2);
    const default_value = try default_dec.read(MutableUnionType);
    try std.testing.expectEqual(@as(i32, 99), default_value.discriminator);
    try std.testing.expectEqualStrings("x", default_value.payload.b.value);

    var appendable_set = buildTypeSet(AppendableUnionType, &.{}, "oracle::AppendableUnion").?;
    const appendable_parsed = parseMinimalUnion(appendable_set.rootMinimal()).?;
    try std.testing.expectEqual(IS_APPENDABLE, appendable_parsed.flags & (IS_FINAL | IS_APPENDABLE | IS_MUTABLE));
    var mutable_set = buildTypeSet(MutableUnionType, &.{}, "oracle::MutableUnion").?;
    const mutable_parsed = parseMinimalUnion(mutable_set.rootMinimal()).?;
    try std.testing.expectEqual(IS_MUTABLE, mutable_parsed.flags & (IS_FINAL | IS_APPENDABLE | IS_MUTABLE));
}

test "non-serialized members are skipped in CDR and TypeObjects" {
    const Sample = struct {
        pub const xtypes_non_serialized = &[_][]const u8{"cached"};
        cached: u32,
        value: u32,
    };
    const value = Sample{ .cached = 9, .value = 7 };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.init(std.testing.allocator, &buf, .little);
    try enc.write(value);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0 }, buf.items);

    var dec = cdr.Decoder.init(buf.items, .little);
    const decoded = try dec.read(Sample);
    try std.testing.expectEqual(@as(u32, 0), decoded.cached);
    try std.testing.expectEqual(@as(u32, 7), decoded.value);

    var set = buildTypeSet(Sample, &.{}, "oracle::Cached").?;
    const parsed = parseMinimalStruct(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 1), parsed.count);
    try std.testing.expectEqual(@as(u32, 1), parsed.members[0].id);
}

test "must-understand members set EMHEADER and TypeObject flags" {
    const Inner = struct {
        pub const xtypes_must_understand = &[_][]const u8{"critical"};
        id: u32,
        critical: u32,
    };
    const Sample = MutableNamed(Inner, "oracle::MustUnderstand");
    const value = Sample{ .value = .{ .id = 1, .critical = 2 } };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.initWithVersion(std.testing.allocator, &buf, .little, .v2);
    try enc.write(value);
    try std.testing.expectEqualSlices(u8, &.{
        16, 0, 0, 0,
        0,  0, 0, 32,
        1,  0, 0, 0,
        1,  0, 0, 160,
        2,  0, 0, 0,
    }, buf.items);

    var dec = cdr.Decoder.initWithVersion(buf.items, .little, .v2);
    const decoded = try dec.read(Sample);
    try std.testing.expectEqual(@as(u32, 1), decoded.value.id);
    try std.testing.expectEqual(@as(u32, 2), decoded.value.critical);

    var set = buildTypeSet(Sample, &.{}, "oracle::MustUnderstand").?;
    const parsed = parseMinimalStruct(set.rootMinimal()).?;
    try std.testing.expect((parsed.members[0].flags & IS_MUST_UNDERSTAND) == 0);
    try std.testing.expect((parsed.members[1].flags & IS_MUST_UNDERSTAND) != 0);
}

test "explicit member ids drive mutable CDR and TypeObjects" {
    const Inner = struct {
        pub const xtypes_member_ids = [_]u32{ 5, 2 };
        first: i32,
        second: cdr.Str,
    };
    const Sample = MutableNamed(Inner, "oracle::IdSample");
    const value = Sample{ .value = .{ .first = 7, .second = .{ .value = "x" } } };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.initWithVersion(std.testing.allocator, &buf, .little, .v2);
    try enc.write(value);
    try std.testing.expectEqualSlices(u8, &.{
        18, 0, 0, 0, // DHEADER excludes trailing payload padding
        5, 0, 0, 32, // member 5, length code 2
        7, 0, 0, 0, // first
        2, 0, 0, 80, // member 2, length code 5
        2,   0, 0, 0, // string length
        'x', 0,
    }, buf.items);

    var dec = cdr.Decoder.initWithVersion(buf.items, .little, .v2);
    const decoded = try dec.read(Sample);
    try std.testing.expectEqual(@as(i32, 7), decoded.value.first);
    try std.testing.expectEqualStrings("x", decoded.value.second.value);

    var set = buildTypeSet(Sample, &.{}, "oracle::IdSample").?;
    const parsed = parseMinimalStruct(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 2), parsed.count);
    try std.testing.expectEqual(@as(u32, 5), parsed.members[0].id);
    try std.testing.expectEqual(@as(u32, 2), parsed.members[1].id);
}

test "custom union descriptors support multiple labels and default members" {
    const Payload = union(enum) {
        a: i32,
        b: cdr.Str,
        c: f64,
    };
    const Custom = struct {
        pub const xtypes_union = UnionInfo{
            .discriminator = i32,
            .name = "oracle::Custom",
            .cases = &.{
                .{ .field = "a", .labels = &.{1} },
                .{ .field = "b", .labels = &.{ 2, 3 } },
                .{ .field = "c", .is_default = true },
            },
        };
        discriminator: i32,
        payload: Payload,
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.init(std.testing.allocator, &buf, .little);
    try enc.write(Custom{ .discriminator = 3, .payload = .{ .b = .{ .value = "x" } } });
    try std.testing.expectEqualSlices(u8, &.{ 3, 0, 0, 0, 2, 0, 0, 0, 'x', 0 }, buf.items);

    var dec = cdr.Decoder.init(buf.items, .little);
    const decoded = try dec.read(Custom);
    try std.testing.expectEqual(@as(i32, 3), decoded.discriminator);
    try std.testing.expectEqualStrings("x", decoded.payload.b.value);

    // A discriminator outside the explicit labels selects the default case.
    var default_buf: std.ArrayList(u8) = .empty;
    defer default_buf.deinit(std.testing.allocator);
    var default_enc = cdr.Encoder.init(std.testing.allocator, &default_buf, .little);
    try default_enc.write(Custom{ .discriminator = 99, .payload = .{ .c = 1.5 } });
    var default_dec = cdr.Decoder.init(default_buf.items, .little);
    const default_value = try default_dec.read(Custom);
    try std.testing.expectEqual(@as(i32, 99), default_value.discriminator);
    try std.testing.expectEqual(@as(f64, 1.5), default_value.payload.c);

    var alloc_dec = cdr.Decoder.init(buf.items, .little);
    const owned = try cdr.decodeAlloc(&alloc_dec, Custom, std.testing.allocator);
    defer cdr.freeDecoded(Custom, &owned, std.testing.allocator);
    try std.testing.expectEqualStrings("x", owned.payload.b.value);

    var set = buildTypeSet(Custom, &.{}, "oracle::Custom").?;
    const parsed = parseMinimalUnion(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 3), parsed.count);
    try std.testing.expectEqual(@as(usize, 1), parsed.members[0].label_count);
    try std.testing.expectEqual(@as(i32, 1), parsed.members[0].labels[0]);
    try std.testing.expectEqual(@as(usize, 2), parsed.members[1].label_count);
    try std.testing.expectEqual(@as(i32, 2), parsed.members[1].labels[0]);
    try std.testing.expectEqual(@as(i32, 3), parsed.members[1].labels[1]);
    try std.testing.expectEqual(@as(usize, 0), parsed.members[2].label_count);
    try std.testing.expect((parsed.members[2].flags & IS_DEFAULT) != 0);
}

test "self-recursive types generate SCC TypeIdentifiers" {
    const Node = struct { id: u32, children: []const @This() };
    try std.testing.expect(supported(Node));

    const list: TypeList = comptime blk: {
        var l = TypeList{};
        if (!collectType(Node, &l)) @compileError("Node should be collectable");
        break :blk l;
    };
    try std.testing.expectEqual(@as(usize, 1), list.count);
    const scc_info = comptime computeSccs(list, @typeName(Node));
    try std.testing.expect(scc_info.recursive[@intCast(scc_info.component[0])]);

    var set = buildTypeSet(Node, &.{}, "demo::Node").?;
    try std.testing.expectEqual(@as(usize, 1), set.count);
    try std.testing.expect(set.scc_recursive[0]);

    const parsed = parseMinimalStruct(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 2), parsed.count);
    const children = parsed.nodes[parsed.members[1].type_node];
    try std.testing.expectEqual(TI_PLAIN_SEQUENCE_SMALL, children.kind);
    const self_ref = parsed.nodes[children.element.?];
    try std.testing.expectEqual(TI_STRONGLY_CONNECTED_COMPONENT, self_ref.kind);
    try std.testing.expectEqual(@as(i32, 1), self_ref.scc_length);
    try std.testing.expectEqual(@as(i32, 1), self_ref.scc_index);
    try std.testing.expectEqualSlices(u8, &set.hashes[0], &self_ref.hash);

    // The component hash hashes the member TypeObject with a zero placeholder.
    var placeholder_set = TypeSet{ .count = 1 };
    placeholder_set.scc_recursive = scc_info.recursive;
    placeholder_set.scc_component = scc_info.component;
    placeholder_set.scc_length = scc_info.length;
    placeholder_set.scc_index = scc_info.index;
    placeholder_set.scc_current_component = 0;
    placeholder_set.scc_placeholder = true;
    const placeholder = generateMinimalFor(Node, &.{}, list, &placeholder_set).?;
    try std.testing.expectEqualSlices(u8, &sccHash(placeholder.slice()), &set.hashes[0]);

    const info = typeInformationSet(&set);
    const parsed_info = parseTypeInformation(info.slice()).?;
    switch (parsed_info.minimal) {
        .scc => |scc| {
            try std.testing.expectEqual(EK_MINIMAL, scc.kind);
            try std.testing.expectEqual(@as(i32, 1), scc.length);
            try std.testing.expectEqual(@as(i32, 1), scc.index);
            try std.testing.expectEqualSlices(u8, &set.hashes[0], &scc.bytes);
        },
        else => return error.TestUnexpectedResult,
    }

    // Mutually recursive types form a length-two SCC.
    try std.testing.expect(supported(MutualA));
    const mutual_list: TypeList = comptime blk: {
        var l = TypeList{};
        if (!collectType(MutualA, &l)) @compileError("MutualA should be collectable");
        break :blk l;
    };
    const mutual_scc = comptime computeSccs(mutual_list, @typeName(MutualA));
    var mutual_set = buildTypeSet(MutualA, &.{}, "MutualA").?;
    try std.testing.expectEqual(@as(usize, 2), mutual_set.count);
    try std.testing.expect(mutual_set.scc_recursive[0]);
    try std.testing.expect(mutual_set.scc_recursive[1]);
    try std.testing.expectEqual(@as(i32, 2), mutual_set.scc_length[0]);
    try std.testing.expectEqual(@as(i32, 2), mutual_set.scc_length[1]);
    // Members are ordered by type name: A before B.
    try std.testing.expectEqual(@as(i32, 2), mutual_set.scc_index[0]);
    try std.testing.expectEqual(@as(i32, 1), mutual_set.scc_index[1]);

    const root_info = parseMinimalStruct(mutual_set.rootMinimal()).?;
    const b_sequence = root_info.nodes[root_info.members[0].type_node];
    try std.testing.expectEqual(TI_PLAIN_SEQUENCE_SMALL, b_sequence.kind);
    const b_reference = root_info.nodes[b_sequence.element.?];
    try std.testing.expectEqual(TI_STRONGLY_CONNECTED_COMPONENT, b_reference.kind);
    try std.testing.expectEqual(@as(i32, 2), b_reference.scc_length);
    try std.testing.expectEqual(@as(i32, 2), b_reference.scc_index);
    try std.testing.expectEqualSlices(u8, &mutual_set.hashes[0], &b_reference.hash);

    var mutual_placeholder = TypeSet{ .count = 2 };
    mutual_placeholder.scc_component = mutual_scc.component;
    mutual_placeholder.scc_length = mutual_scc.length;
    mutual_placeholder.scc_index = mutual_scc.index;
    mutual_placeholder.scc_recursive[0] = true;
    mutual_placeholder.scc_recursive[1] = true;
    mutual_placeholder.scc_current_component = mutual_scc.component[0];
    mutual_placeholder.scc_placeholder = true;
    const a_object = generateMinimalFor(MutualA, &.{}, mutual_list, &mutual_placeholder).?;
    const b_object = generateMinimalFor(MutualB, &.{}, mutual_list, &mutual_placeholder).?;
    const expected_hash = sccHashObjects(&[_][]const u8{ a_object.slice(), b_object.slice() });
    try std.testing.expectEqualSlices(u8, &expected_hash, &mutual_set.hashes[0]);
    try std.testing.expectEqualSlices(u8, &expected_hash, &mutual_set.hashes[1]);

    const mutual_info = typeInformationSet(&mutual_set);
    const parsed_mutual = parseTypeInformation(mutual_info.slice()).?;
    switch (parsed_mutual.minimal) {
        .scc => |scc| {
            try std.testing.expectEqual(EK_MINIMAL, scc.kind);
            try std.testing.expectEqual(@as(i32, 2), scc.length);
            try std.testing.expectEqual(@as(i32, 1), scc.index);
            try std.testing.expectEqualSlices(u8, &mutual_set.hashes[1], &scc.bytes);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "self-recursive dependencies use SCC identifiers in parents" {
    const Node = struct { id: u32, children: []const @This() };
    const Root = struct { node: Node, count: u32 };
    const list: TypeList = comptime blk: {
        var l = TypeList{};
        if (!collectType(Root, &l)) @compileError("Root should be collectable");
        break :blk l;
    };
    try std.testing.expectEqual(@as(usize, 2), list.count);
    const scc_info = comptime computeSccs(list, @typeName(Root));
    try std.testing.expect(scc_info.recursive[@intCast(scc_info.component[0])]);
    try std.testing.expect(!scc_info.recursive[@intCast(scc_info.component[1])]);

    var set = buildTypeSet(Root, &.{}, "demo::Root").?;
    try std.testing.expectEqual(@as(usize, 2), set.count);
    const parsed = parseMinimalStruct(set.rootMinimal()).?;
    const node_ref = parsed.nodes[parsed.members[0].type_node];
    try std.testing.expectEqual(TI_STRONGLY_CONNECTED_COMPONENT, node_ref.kind);
    try std.testing.expectEqual(@as(i32, 1), node_ref.scc_length);
    try std.testing.expectEqual(@as(i32, 1), node_ref.scc_index);
    try std.testing.expectEqualSlices(u8, &set.hashes[0], &node_ref.hash);

    var placeholder_set = TypeSet{ .count = 2 };
    placeholder_set.scc_recursive = scc_info.recursive;
    placeholder_set.scc_component = scc_info.component;
    placeholder_set.scc_length = scc_info.length;
    placeholder_set.scc_index = scc_info.index;
    placeholder_set.scc_current_component = scc_info.component[0];
    placeholder_set.scc_placeholder = true;
    const placeholder = generateMinimalFor(Node, &.{}, list, &placeholder_set).?;
    try std.testing.expectEqualSlices(u8, &sccHash(placeholder.slice()), &set.hashes[0]);

    // TypeInformation carries the recursive dependency as an SCC identifier.
    const info = typeInformationSet(&set);
    try std.testing.expect(std.mem.indexOfScalar(u8, info.slice(), TI_STRONGLY_CONNECTED_COMPONENT) != null);
}

test "fuzz: random XTypes payloads do not panic" {
    var prng = std.Random.DefaultPrng.init(0x78747970);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    var iter: usize = 0;
    while (iter < 4000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        _ = parseTypeInformation(buf[0..len]);
        _ = parseTypeInformationLegacy(buf[0..len]);
        _ = parseTypeLookupRequest(buf[0..len]);
        _ = parseTypeLookupReply(buf[0..len]);
        _ = parseMinimalStruct(buf[0..len]);
        _ = parseMinimalBitset(buf[0..len]);
        _ = parseMinimalEnum(buf[0..len]);
        _ = parseMinimalBitmask(buf[0..len]);
        _ = parseMinimalUnion(buf[0..len]);
    }
}

test "bounded strings and sequences carry bounds into TypeObjects" {
    const Sample = struct {
        name: cdr.BoundedStr(8),
        wide: cdr.BoundedWStr(300),
        values: Sequence(i32, 4),
        big: Sequence(i32, 300),
    };
    var set = buildTypeSet(Sample, &.{}, "oracle::BoundedSample").?;
    const parsed = parseMinimalStruct(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 4), parsed.count);
    const name_node = parsed.nodes[parsed.members[0].type_node];
    try std.testing.expectEqual(TI_STRING8_SMALL, name_node.kind);
    try std.testing.expectEqual(@as(u32, 8), name_node.bound);
    const wide_node = parsed.nodes[parsed.members[1].type_node];
    try std.testing.expectEqual(TI_STRING16_LARGE, wide_node.kind);
    try std.testing.expectEqual(@as(u32, 300), wide_node.bound);
    const values_node = parsed.nodes[parsed.members[2].type_node];
    try std.testing.expectEqual(TI_PLAIN_SEQUENCE_SMALL, values_node.kind);
    try std.testing.expectEqual(@as(u32, 4), values_node.bound);
    try std.testing.expectEqual(TK_INT32, parsed.nodes[values_node.element.?].kind);
    const big_node = parsed.nodes[parsed.members[3].type_node];
    try std.testing.expectEqual(TI_PLAIN_SEQUENCE_LARGE, big_node.kind);
    try std.testing.expectEqual(@as(u32, 300), big_node.bound);
}

test "bounded and unbounded collections are distinguishable under strict bounds" {
    const Bounded = struct { values: Sequence(i32, 4) };
    const Unbounded = struct { values: []const i32 };
    var bounded_set = buildTypeSet(Bounded, &.{}, "oracle::Bounded").?;
    var unbounded_set = buildTypeSet(Unbounded, &.{}, "oracle::Unbounded").?;
    try std.testing.expect(!std.mem.eql(u8, bounded_set.hashes[0][0..], unbounded_set.hashes[0][0..]));

    const bounded_info = parseMinimalStruct(bounded_set.rootMinimal()).?;
    const unbounded_info = parseMinimalStruct(unbounded_set.rootMinimal()).?;
    const strict = AssignabilityOptions{
        .ignore_sequence_bounds = false,
        .ignore_string_bounds = false,
    };
    try std.testing.expect(assignableWithOptions(&unbounded_info, &bounded_info, strict));
    try std.testing.expect(!assignableWithOptions(&bounded_info, &unbounded_info, strict));
}

test "enum default literals set the TypeObject flag" {
    const Color = enum(u32) {
        RED = 1,
        GREEN = 5,
        BLUE = 6,
        pub const xtypes_default_literal = "BLUE";
    };
    const Sample = struct { color: Color };
    var set = buildTypeSet(Sample, &.{}, "oracle::EnumDefault").?;
    const parsed = parseMinimalEnum(set.minimal[0].slice()).?;
    try std.testing.expectEqual(@as(usize, 3), parsed.count);
    try std.testing.expectEqual(@as(i32, 1), parsed.literals[0].value);
    try std.testing.expectEqual(@as(i32, 5), parsed.literals[1].value);
    try std.testing.expectEqual(@as(i32, 6), parsed.literals[2].value);
    try std.testing.expect((parsed.literals[2].flags & IS_DEFAULT) != 0);
    try std.testing.expect((parsed.literals[0].flags & IS_DEFAULT) == 0);
}

test "nested keyed structs set key flags in their TypeObjects" {
    const Inner = struct {
        pub const xtypes_key_fields = &[_][]const u8{"id"};
        id: u32,
        ignored: u32,
    };
    const Outer = struct { inner: Inner, tag: u16 };
    var set = buildTypeSet(Outer, &.{ "inner", "tag" }, "oracle::Outer").?;
    try std.testing.expectEqual(@as(usize, 2), set.count);
    const inner_info = parseMinimalStruct(set.minimal[0].slice()).?;
    try std.testing.expect((inner_info.members[0].flags & IS_KEY) != 0);
    try std.testing.expect((inner_info.members[1].flags & IS_KEY) == 0);
    const outer_info = parseMinimalStruct(set.rootMinimal()).?;
    try std.testing.expect((outer_info.members[0].flags & IS_KEY) != 0);
    try std.testing.expect((outer_info.members[1].flags & IS_KEY) != 0);
}

test {
    _ = @import("xtypes/coercion.zig");
}

test "TypeIdentifier nesting is bounded before Complete reply conversion" {
    var b = Builder{};
    for (0..32) |_| {
        b.putU8(TI_PLAIN_SEQUENCE_SMALL);
        b.putU8(EK_BOTH);
        b.putU16(0);
        b.putU8(1);
    }
    b.putU8(TK_UINT32);
    var cursor = Cursor{ .data = b.out.slice() };
    try std.testing.expectError(error.InvalidTypeIdentifier, readTypeIdentifier(&cursor));
}
