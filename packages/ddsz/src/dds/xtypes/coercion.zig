//! Wire-layout coercion for XTypes primitive widening.
//!
//! When a ddsz reader and writer both advertise a coercion capability, the
//! reader transcodes a writer-typed payload into its own layout before the
//! sample enters the reader queue. Content filters, key extraction and every
//! typed/dynamic decode path then operate on the local layout exactly as they
//! do for identical types.
//!
//! The v5 subset covers final, non-optional structs whose members are
//! primitives, sequences/arrays/maps of primitives, nested final structs of
//! the same subset, string8/string16 members with compatible bounds or
//! identical enum types. Nested collections, unions, optional and extensible
//! types keep the strict type-id rule. v4 peers get strings, v3 peers nested
//! final structs, v2 peers primitive collections and v1 peers flat primitive
//! structs.

const std = @import("std");
const cdr = @import("../../cdr.zig");
const xtypes = @import("../xtypes.zig");

pub const capability_property = "ddsz.type_coercion";
pub const capability_value = "flat_primitive_v1";
pub const capability_v2_property = "ddsz.type_coercion_v2";
pub const capability_v2_value = "primitive_collections_v1";
pub const capability_v3_property = "ddsz.type_coercion_v3";
pub const capability_v3_value = "nested_structs_v1";
pub const capability_v4_property = "ddsz.type_coercion_v4";
pub const capability_v4_value = "strings_v1";
pub const capability_v5_property = "ddsz.type_coercion_v5";
pub const capability_v5_value = "enums_v1";

pub const Error = cdr.Error || error{ TypeMismatch, ValueOutOfRange };

/// A primitive value read from a writer-typed payload. Signed and unsigned
/// integers are kept apart so a signed-to-unsigned conversion can fail on a
/// negative value instead of wrapping.
pub const Primitive = union(enum) {
    boolean: bool,
    int: i64,
    uint: u64,
    float: f64,
    float128: f128,
};

pub fn readPrimitive(dec: *cdr.Decoder, kind: u8) cdr.Error!Primitive {
    return switch (kind) {
        xtypes.TK_BOOLEAN => .{ .boolean = try dec.readBool() },
        xtypes.TK_BYTE, xtypes.TK_UINT8 => .{ .uint = try dec.readU8() },
        // ddsz maps Zig `i8` (IDL char and int8) to TK_CHAR8, so the byte is
        // sign-extended when widened. IDL octet/uint8 use TK_BYTE above.
        xtypes.TK_CHAR8, xtypes.TK_INT8 => .{ .int = try dec.readI8() },
        xtypes.TK_UINT16, xtypes.TK_CHAR16 => .{ .uint = try dec.readU16() },
        xtypes.TK_INT16 => .{ .int = try dec.readI16() },
        xtypes.TK_UINT32 => .{ .uint = try dec.readU32() },
        xtypes.TK_INT32 => .{ .int = try dec.readI32() },
        xtypes.TK_UINT64 => .{ .uint = try dec.readU64() },
        xtypes.TK_INT64 => .{ .int = try dec.readI64() },
        xtypes.TK_FLOAT32 => .{ .float = try dec.readF32() },
        xtypes.TK_FLOAT64 => .{ .float = try dec.readF64() },
        xtypes.TK_FLOAT128 => .{ .float128 = try dec.readF128() },
        else => error.UnsupportedType,
    };
}

fn booleanValue(value: Primitive) Error!bool {
    return switch (value) {
        .boolean => |v| v,
        .int => |v| v != 0,
        .uint => |v| v != 0,
        else => error.TypeMismatch,
    };
}

fn intValue(value: Primitive) Error!i64 {
    return switch (value) {
        .int => |v| v,
        .uint => |v| std.math.cast(i64, v) orelse error.ValueOutOfRange,
        .boolean => |v| @intFromBool(v),
        else => error.TypeMismatch,
    };
}

fn uintValue(value: Primitive) Error!u64 {
    return switch (value) {
        .uint => |v| v,
        .int => |v| std.math.cast(u64, v) orelse error.ValueOutOfRange,
        .boolean => |v| @intFromBool(v),
        else => error.TypeMismatch,
    };
}

fn floatValue(value: Primitive) Error!f64 {
    return switch (value) {
        .float => |v| v,
        .float128 => |v| @floatCast(v),
        .int => |v| @floatFromInt(v),
        .uint => |v| @floatFromInt(v),
        .boolean => |v| @floatFromInt(@intFromBool(v)),
    };
}

fn float128Value(value: Primitive) Error!f128 {
    return switch (value) {
        .float128 => |v| v,
        .float => |v| @floatCast(v),
        .int => |v| @floatFromInt(v),
        .uint => |v| @floatFromInt(v),
        .boolean => |v| @floatFromInt(@intFromBool(v)),
    };
}

fn castInt(comptime T: type, value: Primitive) Error!T {
    return std.math.cast(T, try intValue(value)) orelse error.ValueOutOfRange;
}

fn castUint(comptime T: type, value: Primitive) Error!T {
    return std.math.cast(T, try uintValue(value)) orelse error.ValueOutOfRange;
}

fn castFloat(comptime T: type, value: Primitive) Error!T {
    return @floatCast(try floatValue(value));
}

pub fn writePrimitive(enc: *cdr.Encoder, kind: u8, value: Primitive) Error!void {
    switch (kind) {
        xtypes.TK_BOOLEAN => try enc.writeBool(try booleanValue(value)),
        xtypes.TK_BYTE, xtypes.TK_UINT8 => try enc.writeU8(try castUint(u8, value)),
        xtypes.TK_CHAR8, xtypes.TK_INT8 => try enc.writeI8(try castInt(i8, value)),
        xtypes.TK_UINT16, xtypes.TK_CHAR16 => try enc.writeU16(try castUint(u16, value)),
        xtypes.TK_INT16 => try enc.writeI16(try castInt(i16, value)),
        xtypes.TK_UINT32 => try enc.writeU32(try castUint(u32, value)),
        xtypes.TK_INT32 => try enc.writeI32(try castInt(i32, value)),
        xtypes.TK_UINT64 => try enc.writeU64(try castUint(u64, value)),
        xtypes.TK_INT64 => try enc.writeI64(try castInt(i64, value)),
        xtypes.TK_FLOAT32 => try enc.writeF32(try castFloat(f32, value)),
        xtypes.TK_FLOAT64 => try enc.writeF64(try castFloat(f64, value)),
        xtypes.TK_FLOAT128 => try enc.writeF128(try float128Value(value)),
        else => return error.UnsupportedType,
    }
}

pub const MapPair = struct {
    key: Primitive,
    value: Primitive,
};

/// One decoded writer member. Collections are stored as flat primitive
/// slices; arrays keep the row-major element order. Nested structs store their
/// writer-order member values.
pub const NodeValue = union(enum) {
    primitive: Primitive,
    sequence: []Primitive,
    array: []Primitive,
    map: []MapPair,
    struct_value: []NodeValue,
    string: []const u8,
    wstring: []const u16,
    enum_value: u64,
};

const PrimitivePlan = struct {
    reader_kind: u8,
    writer_kind: u8,
};

const SequencePlan = struct {
    reader_kind: u8,
    writer_kind: u8,
    reader_bound: u32,
};

const ArrayPlan = struct {
    reader_kind: u8,
    writer_kind: u8,
    length: usize,
};

const MapPlan = struct {
    reader_key: u8,
    writer_key: u8,
    reader_value: u8,
    writer_value: u8,
    reader_bound: u32,
};

const StringPlan = struct {
    reader_kind: u8,
    writer_kind: u8,
    reader_bound: u32,
    wide: bool,
};

const EnumPlan = struct {
    bit_bound: u16,
};

pub const MemberPlan = union(enum) {
    primitive: PrimitivePlan,
    sequence: SequencePlan,
    array: ArrayPlan,
    map: MapPlan,
    struct_plan: *StructPlan,
    string: StringPlan,
    enum_value: EnumPlan,
};

pub const Slot = struct {
    reader_index: u16,
    plan: MemberPlan,
};

pub const StructPlan = struct {
    /// Writer member order; `reader_index` locates the corresponding local
    /// member.
    members: []Slot,
    /// Reader member index -> slot index (writer member index).
    reader_to_slot: []u16,
    writer_count: u16,
    reader_count: u16,
};

const no_slot: u16 = 0xffff;

fn planFor(
    alloc: std.mem.Allocator,
    reader: *const xtypes.StructInfo,
    rnode: xtypes.TypeIdNode,
    writer: *const xtypes.StructInfo,
    wnode: xtypes.TypeIdNode,
    resolver: ?xtypes.TypeObjectResolver,
    depth: usize,
) ?MemberPlan {
    if (xtypes.isPrimitiveKind(rnode.kind) and xtypes.isPrimitiveKind(wnode.kind)) {
        return .{ .primitive = .{ .reader_kind = rnode.kind, .writer_kind = wnode.kind } };
    }
    if (xtypes.isSequenceKind(rnode.kind) and xtypes.isSequenceKind(wnode.kind)) {
        const re = reader.nodes[rnode.element orelse return null];
        const we = writer.nodes[wnode.element orelse return null];
        if (!xtypes.isPrimitiveKind(re.kind) or !xtypes.isPrimitiveKind(we.kind)) return null;
        return .{ .sequence = .{
            .reader_kind = re.kind,
            .writer_kind = we.kind,
            .reader_bound = rnode.bound,
        } };
    }
    if (xtypes.isArrayKind(rnode.kind) and xtypes.isArrayKind(wnode.kind)) {
        const re = reader.nodes[rnode.element orelse return null];
        const we = writer.nodes[wnode.element orelse return null];
        if (!xtypes.isPrimitiveKind(re.kind) or !xtypes.isPrimitiveKind(we.kind)) return null;
        return .{ .array = .{
            .reader_kind = re.kind,
            .writer_kind = we.kind,
            .length = xtypes.arrayElementCount(rnode) orelse return null,
        } };
    }
    if (xtypes.isMapKind(rnode.kind) and xtypes.isMapKind(wnode.kind)) {
        const rkey = reader.nodes[rnode.key orelse return null];
        const wkey = writer.nodes[wnode.key orelse return null];
        const rvalue = reader.nodes[rnode.element orelse return null];
        const wvalue = writer.nodes[wnode.element orelse return null];
        if (!xtypes.isPrimitiveKind(rkey.kind) or !xtypes.isPrimitiveKind(wkey.kind)) return null;
        if (!xtypes.isPrimitiveKind(rvalue.kind) or !xtypes.isPrimitiveKind(wvalue.kind)) return null;
        return .{ .map = .{
            .reader_key = rkey.kind,
            .writer_key = wkey.kind,
            .reader_value = rvalue.kind,
            .writer_value = wvalue.kind,
            .reader_bound = rnode.bound,
        } };
    }
    if (xtypes.isStringKind(rnode.kind) and xtypes.isStringKind(wnode.kind)) {
        if (xtypes.isString16Kind(rnode.kind) != xtypes.isString16Kind(wnode.kind)) return null;
        return .{ .string = .{
            .reader_kind = rnode.kind,
            .writer_kind = wnode.kind,
            .reader_bound = rnode.bound,
            .wide = xtypes.isString16Kind(rnode.kind),
        } };
    }
    if (xtypes.isHashTypeNode(rnode) and xtypes.isHashTypeNode(wnode)) {
        if (xtypes.resolveNestedStruct(resolver, rnode)) |reader_nested| {
            const writer_nested = xtypes.resolveNestedStruct(resolver, wnode) orelse return null;
            const nested = alloc.create(StructPlan) catch return null;
            nested.* = buildPlan(alloc, &reader_nested, &writer_nested, resolver, depth + 1) catch return null;
            return .{ .struct_plan = nested };
        }
        if (xtypes.resolveEnum(resolver, rnode)) |reader_enum| {
            const writer_enum = xtypes.resolveEnum(resolver, wnode) orelse return null;
            if (!std.mem.eql(u8, &rnode.hash, &wnode.hash) or
                rnode.scc_length != wnode.scc_length or
                rnode.scc_index != wnode.scc_index) return null;
            if (reader_enum.bit_bound != writer_enum.bit_bound) return null;
            return .{ .enum_value = .{ .bit_bound = reader_enum.bit_bound } };
        }
        return null;
    }
    return null;
}

fn buildPlan(
    alloc: std.mem.Allocator,
    reader: *const xtypes.StructInfo,
    writer: *const xtypes.StructInfo,
    resolver: ?xtypes.TypeObjectResolver,
    depth: usize,
) !StructPlan {
    if (depth > xtypes.MAX_NESTED_COERCION_DEPTH) return error.TypeMismatch;
    const slots = try alloc.alloc(Slot, writer.count);
    const reader_to_slot = try alloc.alloc(u16, reader.count);
    @memset(reader_to_slot, no_slot);
    for (writer.members[0..writer.count], 0..) |wm, writer_index| {
        var matched = false;
        for (reader.members[0..reader.count], 0..) |rm, reader_index| {
            if (rm.id != wm.id) continue;
            const plan = planFor(
                alloc,
                reader,
                reader.nodes[rm.type_node],
                writer,
                writer.nodes[wm.type_node],
                resolver,
                depth,
            ) orelse return error.TypeMismatch;
            slots[writer_index] = .{ .reader_index = @intCast(reader_index), .plan = plan };
            reader_to_slot[reader_index] = @intCast(writer_index);
            matched = true;
            break;
        }
        if (!matched) return error.TypeMismatch;
    }
    return .{
        .members = slots,
        .reader_to_slot = reader_to_slot,
        .writer_count = @intCast(writer.count),
        .reader_count = @intCast(reader.count),
    };
}

fn primitiveSize(kind: u8) usize {
    return switch (kind) {
        xtypes.TK_INT16, xtypes.TK_UINT16, xtypes.TK_CHAR16 => 2,
        xtypes.TK_INT32, xtypes.TK_UINT32, xtypes.TK_FLOAT32 => 4,
        xtypes.TK_INT64, xtypes.TK_UINT64, xtypes.TK_FLOAT64 => 8,
        xtypes.TK_FLOAT128 => 16,
        else => 1,
    };
}

fn readEnum(dec: *cdr.Decoder, bit_bound: u16) Error!u64 {
    return switch (bit_bound) {
        8 => try dec.readU8(),
        16 => try dec.readU16(),
        32 => try dec.readU32(),
        64 => try dec.readU64(),
        else => error.UnsupportedType,
    };
}

fn writeEnum(enc: *cdr.Encoder, bit_bound: u16, value: u64) Error!void {
    switch (bit_bound) {
        8 => try enc.writeU8(std.math.cast(u8, value) orelse return error.ValueOutOfRange),
        16 => try enc.writeU16(std.math.cast(u16, value) orelse return error.ValueOutOfRange),
        32 => try enc.writeU32(std.math.cast(u32, value) orelse return error.ValueOutOfRange),
        64 => try enc.writeU64(value),
        else => return error.UnsupportedType,
    }
}

fn readNode(dec: *cdr.Decoder, alloc: std.mem.Allocator, plan: MemberPlan) Error!NodeValue {
    return switch (plan) {
        .primitive => |p| .{ .primitive = try readPrimitive(dec, p.writer_kind) },
        .sequence => |p| blk: {
            const count = try dec.readU32();
            if (count > dec.remaining() / primitiveSize(p.writer_kind)) return error.EndOfBuffer;
            const values = try alloc.alloc(Primitive, count);
            for (values) |*value| value.* = try readPrimitive(dec, p.writer_kind);
            break :blk .{ .sequence = values };
        },
        .array => |p| blk: {
            const values = try alloc.alloc(Primitive, p.length);
            for (values) |*value| value.* = try readPrimitive(dec, p.writer_kind);
            break :blk .{ .array = values };
        },
        .map => |p| blk: {
            const count = try dec.readU32();
            const min_size = primitiveSize(p.writer_key) + primitiveSize(p.writer_value);
            if (count > dec.remaining() / min_size) return error.EndOfBuffer;
            const pairs = try alloc.alloc(MapPair, count);
            for (pairs) |*pair| {
                pair.key = try readPrimitive(dec, p.writer_key);
                pair.value = try readPrimitive(dec, p.writer_value);
            }
            break :blk .{ .map = pairs };
        },
        .struct_plan => |p| blk: {
            const values = try alloc.alloc(NodeValue, p.writer_count);
            for (p.members, 0..) |slot, index| {
                values[index] = try readNode(dec, alloc, slot.plan);
            }
            break :blk .{ .struct_value = values };
        },
        .string => |p| if (p.wide)
            .{ .wstring = try dec.readWStringAlloc(alloc) }
        else
            .{ .string = try dec.readString() },
        .enum_value => |p| .{ .enum_value = try readEnum(dec, p.bit_bound) },
    };
}

fn writeNode(enc: *cdr.Encoder, plan: MemberPlan, value: NodeValue) Error!void {
    switch (plan) {
        .primitive => |p| {
            const primitive = switch (value) {
                .primitive => |v| v,
                else => return error.TypeMismatch,
            };
            try writePrimitive(enc, p.reader_kind, primitive);
        },
        .sequence => |p| {
            const values = switch (value) {
                .sequence => |v| v,
                else => return error.TypeMismatch,
            };
            if (p.reader_bound != 0 and values.len > p.reader_bound) return error.ValueOutOfRange;
            if (values.len > std.math.maxInt(u32)) return error.ValueOutOfRange;
            try enc.writeU32(@intCast(values.len));
            for (values) |primitive| try writePrimitive(enc, p.reader_kind, primitive);
        },
        .array => |p| {
            const values = switch (value) {
                .array => |v| v,
                else => return error.TypeMismatch,
            };
            if (values.len != p.length) return error.TypeMismatch;
            for (values) |primitive| try writePrimitive(enc, p.reader_kind, primitive);
        },
        .map => |p| {
            const pairs = switch (value) {
                .map => |v| v,
                else => return error.TypeMismatch,
            };
            if (p.reader_bound != 0 and pairs.len > p.reader_bound) return error.ValueOutOfRange;
            if (pairs.len > std.math.maxInt(u32)) return error.ValueOutOfRange;
            try enc.writeU32(@intCast(pairs.len));
            for (pairs) |pair| {
                try writePrimitive(enc, p.reader_key, pair.key);
                try writePrimitive(enc, p.reader_value, pair.value);
            }
        },
        .struct_plan => |p| {
            const values = switch (value) {
                .struct_value => |v| v,
                else => return error.TypeMismatch,
            };
            if (values.len != p.writer_count) return error.TypeMismatch;
            for (0..p.reader_count) |reader_index| {
                const writer_index = p.reader_to_slot[reader_index];
                if (writer_index == no_slot) return error.TypeMismatch;
                const slot = p.members[writer_index];
                if (slot.reader_index != reader_index) return error.TypeMismatch;
                try writeNode(enc, slot.plan, values[writer_index]);
            }
        },
        .string => |p| {
            if (p.wide) {
                const text = switch (value) {
                    .wstring => |v| v,
                    else => return error.TypeMismatch,
                };
                if (p.reader_bound != 0 and text.len > p.reader_bound) return error.ValueOutOfRange;
                try enc.writeWString(text);
            } else {
                const text = switch (value) {
                    .string => |v| v,
                    else => return error.TypeMismatch,
                };
                if (p.reader_bound != 0 and text.len > p.reader_bound) return error.ValueOutOfRange;
                try enc.writeString(text);
            }
        },
        .enum_value => |p| {
            const enum_value = switch (value) {
                .enum_value => |v| v,
                else => return error.TypeMismatch,
            };
            try writeEnum(enc, p.bit_bound, enum_value);
        },
    }
}

/// Transcode a writer-typed payload into the reader layout described by
/// `plan`. The returned buffer includes a fresh encapsulation header and must
/// be released with the same allocator.
pub fn transcode(
    gpa: std.mem.Allocator,
    plan: *const StructPlan,
    payload: []const u8,
    profile: cdr.CollectionProfile,
) Error![]u8 {
    const hdr = try cdr.parseEncapsulation(payload);
    switch (hdr.representation) {
        .pl_cdr_be, .pl_cdr_le, .pl_cdr2_be, .pl_cdr2_le, .d_cdr2_be, .d_cdr2_le => return error.UnsupportedType,
        else => {},
    }

    var dec = cdr.Decoder.initWithVersion(
        payload[cdr.ENCAPSULATION_SIZE..],
        hdr.representation.endian(),
        hdr.representation.version(),
    );
    dec.collection_profile = profile;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var values: [xtypes.MAX_STRUCT_MEMBERS]NodeValue = undefined;
    for (plan.members, 0..) |slot, writer_index| {
        values[writer_index] = try readNode(&dec, arena.allocator(), slot.plan);
    }

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var enc = try cdr.beginEncapsulated(gpa, &buf, hdr.representation);
    enc.collection_profile = profile;
    for (0..plan.reader_count) |reader_index| {
        const writer_index = plan.reader_to_slot[reader_index];
        if (writer_index == no_slot) return error.TypeMismatch;
        const slot = plan.members[writer_index];
        if (slot.reader_index != reader_index) return error.TypeMismatch;
        try writeNode(&enc, slot.plan, values[writer_index]);
    }
    return try buf.toOwnedSlice(gpa);
}

fn sameRef(a: xtypes.TypeIdRef, b: xtypes.TypeIdRef) bool {
    return std.mem.eql(u8, &a.hash, &b.hash) and
        a.scc_length == b.scc_length and
        a.scc_index == b.scc_index;
}

/// Per-reader cache of coercion plans. The participant mutex protects the
/// cache: it is only used from the receive pipeline.
pub const Cache = struct {
    local_ref: ?xtypes.TypeIdRef = null,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    pub const Entry = struct {
        ref: xtypes.TypeIdRef,
        arena: std.heap.ArenaAllocator,
        plan: StructPlan,
        compatible: bool,
    };

    fn clear(self: *Cache) void {
        for (self.entries.items) |*entry| entry.arena.deinit();
        self.entries.clearRetainingCapacity();
    }

    pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        self.clear();
        self.entries.deinit(gpa);
    }

    /// Resolve a writer layout against the local reader layout. Returns null
    /// when the types are identical or when either TypeObject cannot be
    /// parsed. A non-null entry is only coercible when `compatible` is true.
    pub fn resolve(
        self: *Cache,
        gpa: std.mem.Allocator,
        local_ref: xtypes.TypeIdRef,
        local_object: []const u8,
        remote_ref: xtypes.TypeIdRef,
        remote_object: []const u8,
        resolver: ?xtypes.TypeObjectResolver,
    ) ?*const Entry {
        if (sameRef(local_ref, remote_ref)) return null;
        if (self.local_ref == null or !sameRef(self.local_ref.?, local_ref)) {
            self.clear();
            self.local_ref = local_ref;
        }
        for (self.entries.items) |*entry| {
            if (sameRef(entry.ref, remote_ref)) return entry;
        }
        const local_info = xtypes.parseMinimalStruct(local_object) orelse return null;
        const writer_info = xtypes.parseMinimalStruct(remote_object) orelse return null;
        var entry = Entry{
            .ref = remote_ref,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .plan = undefined,
            .compatible = false,
        };
        entry.compatible = xtypes.enumCoercibleCompatible(&local_info, &writer_info, resolver, 0);
        if (entry.compatible) {
            entry.plan = buildPlan(entry.arena.allocator(), &local_info, &writer_info, resolver, 0) catch {
                entry.arena.deinit();
                return null;
            };
        }
        self.entries.append(gpa, entry) catch {
            entry.arena.deinit();
            return null;
        };
        return &self.entries.items[self.entries.items.len - 1];
    }
};

fn testTypeInfo(comptime T: type) !xtypes.Owned {
    return (try xtypes.buildOwned(std.testing.allocator, T, &.{}, "WidenCoercionTest")) orelse
        return error.UnsupportedType;
}

fn testRef(owned: *const xtypes.Owned) xtypes.TypeIdRef {
    return .{
        .hash = owned.root_hash,
        .scc_length = owned.root_scc_length,
        .scc_index = owned.root_scc_index,
    };
}

fn resolvePlanWithResolver(
    cache: *Cache,
    reader_info: *const xtypes.Owned,
    writer_info: *const xtypes.Owned,
    resolver: ?xtypes.TypeObjectResolver,
) ?*const Cache.Entry {
    return cache.resolve(
        std.testing.allocator,
        testRef(reader_info),
        reader_info.root_object,
        testRef(writer_info),
        writer_info.root_object,
        resolver,
    );
}

fn resolvePlan(cache: *Cache, reader_info: *const xtypes.Owned, writer_info: *const xtypes.Owned) ?*const Cache.Entry {
    return resolvePlanWithResolver(cache, reader_info, writer_info, null);
}

test "primitive widening transcodes writer layout to reader layout" {
    const WriterT = struct { value: i8, tag: u32 };
    const ReaderT = struct { value: i16, tag: u64 };

    var writer_info = try testTypeInfo(WriterT);
    defer writer_info.deinit(std.testing.allocator);
    var reader_info = try testTypeInfo(ReaderT);
    defer reader_info.deinit(std.testing.allocator);

    var cache = Cache{};
    defer cache.deinit(std.testing.allocator);
    const entry = resolvePlan(&cache, &reader_info, &writer_info).?;
    try std.testing.expect(entry.compatible);

    for ([_]cdr.RepresentationIdentifier{ .cdr_le, .cdr_be, .cdr2_le, .cdr2_be }) |representation| {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(std.testing.allocator);
        var enc = try cdr.beginEncapsulated(std.testing.allocator, &payload, representation);
        try enc.write(WriterT{ .value = -5, .tag = 7 });

        const coerced = try transcode(std.testing.allocator, &entry.plan, payload.items, .standard);
        defer std.testing.allocator.free(coerced);

        const hdr = try cdr.parseEncapsulation(coerced);
        var dec = cdr.Decoder.initWithVersion(
            coerced[cdr.ENCAPSULATION_SIZE..],
            hdr.representation.endian(),
            hdr.representation.version(),
        );
        const value = try dec.read(ReaderT);
        try std.testing.expectEqual(@as(i16, -5), value.value);
        try std.testing.expectEqual(@as(u64, 7), value.tag);
    }
}

test "primitive sequence and array widening transcode" {
    const WriterT = struct { values: []const i8, tag: u32 };
    const ReaderT = struct { values: []const i16, tag: u64 };

    var writer_info = try testTypeInfo(WriterT);
    defer writer_info.deinit(std.testing.allocator);
    var reader_info = try testTypeInfo(ReaderT);
    defer reader_info.deinit(std.testing.allocator);

    var cache = Cache{};
    defer cache.deinit(std.testing.allocator);
    const entry = resolvePlan(&cache, &reader_info, &writer_info).?;
    try std.testing.expect(entry.compatible);

    const source = [_]i8{ -5, 6, 7 };
    for ([_]cdr.RepresentationIdentifier{ .cdr_le, .cdr_be, .cdr2_le, .cdr2_be }) |representation| {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(std.testing.allocator);
        var enc = try cdr.beginEncapsulated(std.testing.allocator, &payload, representation);
        try enc.write(WriterT{ .values = &source, .tag = 9 });

        const coerced = try transcode(std.testing.allocator, &entry.plan, payload.items, .standard);
        defer std.testing.allocator.free(coerced);

        const hdr = try cdr.parseEncapsulation(coerced);
        var dec = cdr.Decoder.initWithVersion(
            coerced[cdr.ENCAPSULATION_SIZE..],
            hdr.representation.endian(),
            hdr.representation.version(),
        );
        const value = try cdr.decodeAlloc(&dec, ReaderT, std.testing.allocator);
        defer cdr.freeDecoded(ReaderT, &value, std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 3), value.values.len);
        try std.testing.expectEqual(@as(i16, -5), value.values[0]);
        try std.testing.expectEqual(@as(i16, 6), value.values[1]);
        try std.testing.expectEqual(@as(i16, 7), value.values[2]);
        try std.testing.expectEqual(@as(u64, 9), value.tag);
    }

    const ArrayWriter = struct { values: [3]i8 };
    const ArrayReader = struct { values: [3]i16 };
    var array_writer_info = try testTypeInfo(ArrayWriter);
    defer array_writer_info.deinit(std.testing.allocator);
    var array_reader_info = try testTypeInfo(ArrayReader);
    defer array_reader_info.deinit(std.testing.allocator);
    var array_cache = Cache{};
    defer array_cache.deinit(std.testing.allocator);
    const array_entry = resolvePlan(&array_cache, &array_reader_info, &array_writer_info).?;
    try std.testing.expect(array_entry.compatible);

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(std.testing.allocator);
    var enc = try cdr.beginEncapsulated(std.testing.allocator, &payload, .cdr_le);
    try enc.write(ArrayWriter{ .values = .{ -5, 6, 7 } });
    const coerced = try transcode(std.testing.allocator, &array_entry.plan, payload.items, .standard);
    defer std.testing.allocator.free(coerced);
    const hdr = try cdr.parseEncapsulation(coerced);
    var dec = cdr.Decoder.initWithVersion(coerced[cdr.ENCAPSULATION_SIZE..], hdr.representation.endian(), hdr.representation.version());
    const value = try dec.read(ArrayReader);
    try std.testing.expectEqual(@as(i16, -5), value.values[0]);
    try std.testing.expectEqual(@as(i16, 7), value.values[2]);
}

test "nested struct widening transcodes through the type-object resolver" {
    const InnerWriter = struct { value: i8 };
    const InnerReader = struct { value: i16 };
    const WriterT = struct { inner: InnerWriter, tag: u32 };
    const ReaderT = struct { inner: InnerReader, tag: u64 };

    var writer_info = try testTypeInfo(WriterT);
    defer writer_info.deinit(std.testing.allocator);
    var reader_info = try testTypeInfo(ReaderT);
    defer reader_info.deinit(std.testing.allocator);

    const Key = struct { hash: [14]u8, length: i32, index: i32 };
    var objects = std.AutoHashMap(Key, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for (0..writer_info.object_count) |index| {
        try objects.put(.{
            .hash = writer_info.hashes[index],
            .length = writer_info.object_scc_lengths[index],
            .index = writer_info.object_scc_indexes[index],
        }, writer_info.objects[index]);
    }
    for (0..reader_info.object_count) |index| {
        try objects.put(.{
            .hash = reader_info.hashes[index],
            .length = reader_info.object_scc_lengths[index],
            .index = reader_info.object_scc_indexes[index],
        }, reader_info.objects[index]);
    }
    const resolver = xtypes.TypeObjectResolver{ .ctx = &objects, .lookup = struct {
        fn lookup(ctx: *anyopaque, hash: [14]u8, length: i32, index: i32) ?[]const u8 {
            const map: *const std.AutoHashMap(Key, []const u8) = @ptrCast(@alignCast(ctx));
            return map.get(.{ .hash = hash, .length = length, .index = index });
        }
    }.lookup };

    var cache = Cache{};
    defer cache.deinit(std.testing.allocator);
    const entry = resolvePlanWithResolver(&cache, &reader_info, &writer_info, resolver).?;
    try std.testing.expect(entry.compatible);

    for ([_]cdr.RepresentationIdentifier{ .cdr_le, .cdr2_le }) |representation| {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(std.testing.allocator);
        var enc = try cdr.beginEncapsulated(std.testing.allocator, &payload, representation);
        try enc.write(WriterT{ .inner = .{ .value = -5 }, .tag = 7 });

        const coerced = try transcode(std.testing.allocator, &entry.plan, payload.items, .standard);
        defer std.testing.allocator.free(coerced);

        const hdr = try cdr.parseEncapsulation(coerced);
        var dec = cdr.Decoder.initWithVersion(
            coerced[cdr.ENCAPSULATION_SIZE..],
            hdr.representation.endian(),
            hdr.representation.version(),
        );
        const value = try dec.read(ReaderT);
        try std.testing.expectEqual(@as(i16, -5), value.inner.value);
        try std.testing.expectEqual(@as(u64, 7), value.tag);
    }
}

test "string members transcode alongside widened primitives" {
    const WriterT = struct { name: cdr.Str, value: i8 };
    const ReaderT = struct { name: cdr.Str, value: i16 };

    var writer_info = try testTypeInfo(WriterT);
    defer writer_info.deinit(std.testing.allocator);
    var reader_info = try testTypeInfo(ReaderT);
    defer reader_info.deinit(std.testing.allocator);

    var cache = Cache{};
    defer cache.deinit(std.testing.allocator);
    const entry = resolvePlan(&cache, &reader_info, &writer_info).?;
    try std.testing.expect(entry.compatible);

    for ([_]cdr.RepresentationIdentifier{ .cdr_le, .cdr2_le }) |representation| {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(std.testing.allocator);
        var enc = try cdr.beginEncapsulated(std.testing.allocator, &payload, representation);
        try enc.write(WriterT{ .name = .{ .value = "hello" }, .value = -5 });

        const coerced = try transcode(std.testing.allocator, &entry.plan, payload.items, .standard);
        defer std.testing.allocator.free(coerced);

        const hdr = try cdr.parseEncapsulation(coerced);
        var dec = cdr.Decoder.initWithVersion(
            coerced[cdr.ENCAPSULATION_SIZE..],
            hdr.representation.endian(),
            hdr.representation.version(),
        );
        const value = try dec.read(ReaderT);
        try std.testing.expectEqualStrings("hello", value.name.value);
        try std.testing.expectEqual(@as(i16, -5), value.value);
    }
}

test "identical enum members transcode alongside widened primitives" {
    const Color = enum(u32) { red, green, blue };
    const WriterT = struct { color: Color, value: i8 };
    const ReaderT = struct { color: Color, value: i16 };

    var writer_info = try testTypeInfo(WriterT);
    defer writer_info.deinit(std.testing.allocator);
    var reader_info = try testTypeInfo(ReaderT);
    defer reader_info.deinit(std.testing.allocator);

    const Key = struct { hash: [14]u8, length: i32, index: i32 };
    var objects = std.AutoHashMap(Key, []const u8).init(std.testing.allocator);
    defer objects.deinit();
    for (0..writer_info.object_count) |index| {
        try objects.put(.{
            .hash = writer_info.hashes[index],
            .length = writer_info.object_scc_lengths[index],
            .index = writer_info.object_scc_indexes[index],
        }, writer_info.objects[index]);
    }
    for (0..reader_info.object_count) |index| {
        try objects.put(.{
            .hash = reader_info.hashes[index],
            .length = reader_info.object_scc_lengths[index],
            .index = reader_info.object_scc_indexes[index],
        }, reader_info.objects[index]);
    }
    const resolver = xtypes.TypeObjectResolver{ .ctx = &objects, .lookup = struct {
        fn lookup(ctx: *anyopaque, hash: [14]u8, length: i32, index: i32) ?[]const u8 {
            const map: *const std.AutoHashMap(Key, []const u8) = @ptrCast(@alignCast(ctx));
            return map.get(.{ .hash = hash, .length = length, .index = index });
        }
    }.lookup };

    var cache = Cache{};
    defer cache.deinit(std.testing.allocator);
    const entry = resolvePlanWithResolver(&cache, &reader_info, &writer_info, resolver).?;
    try std.testing.expect(entry.compatible);

    for ([_]cdr.RepresentationIdentifier{ .cdr_le, .cdr2_le }) |representation| {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(std.testing.allocator);
        var enc = try cdr.beginEncapsulated(std.testing.allocator, &payload, representation);
        try enc.write(WriterT{ .color = .green, .value = -5 });

        const coerced = try transcode(std.testing.allocator, &entry.plan, payload.items, .standard);
        defer std.testing.allocator.free(coerced);

        const hdr = try cdr.parseEncapsulation(coerced);
        var dec = cdr.Decoder.initWithVersion(
            coerced[cdr.ENCAPSULATION_SIZE..],
            hdr.representation.endian(),
            hdr.representation.version(),
        );
        const value = try dec.read(ReaderT);
        try std.testing.expectEqual(Color.green, value.color);
        try std.testing.expectEqual(@as(i16, -5), value.value);
    }
}

test "primitive widening rejects narrowing and extensible payloads" {
    const WriterT = struct { value: i16 };
    const ReaderT = struct { value: i8 };

    var writer_info = try testTypeInfo(WriterT);
    defer writer_info.deinit(std.testing.allocator);
    var reader_info = try testTypeInfo(ReaderT);
    defer reader_info.deinit(std.testing.allocator);
    var cache = Cache{};
    defer cache.deinit(std.testing.allocator);
    const entry = resolvePlan(&cache, &reader_info, &writer_info).?;
    try std.testing.expect(!entry.compatible);

    // A mutable/parameter-list representation is outside the final scope.
    const SameWriter = struct { value: i16 };
    const SameReader = struct { value: i32 };
    var same_writer_info = try testTypeInfo(SameWriter);
    defer same_writer_info.deinit(std.testing.allocator);
    var same_reader_info = try testTypeInfo(SameReader);
    defer same_reader_info.deinit(std.testing.allocator);
    var same_cache = Cache{};
    defer same_cache.deinit(std.testing.allocator);
    const same_entry = resolvePlan(&same_cache, &same_reader_info, &same_writer_info).?;
    try std.testing.expect(same_entry.compatible);

    var pl_payload: std.ArrayList(u8) = .empty;
    defer pl_payload.deinit(std.testing.allocator);
    var pl_enc = try cdr.beginEncapsulated(std.testing.allocator, &pl_payload, .pl_cdr_le);
    try pl_enc.write(SameWriter{ .value = 1 });
    try std.testing.expectError(
        error.UnsupportedType,
        transcode(std.testing.allocator, &same_entry.plan, pl_payload.items, .standard),
    );
}
