//! Runtime dynamic types and dynamic data for DDS topics.
//!
//! A `DynamicType` describes a struct whose members are primitives, strings,
//! sequences, arrays, maps, enums, unions, optional members or nested structs.
//! `Value` carries one sample; `Writer`/`Reader` encode and decode it with the
//! same CDR1/XCDR2 alignment rules as the comptime codec. Dynamic endpoints
//! advertise only the type name, so peers match through the XTypes type-name
//! fallback. Members marked `key` use the DDS big-endian key serialization and
//! KeyHash, enabling keyed topics, dispose and unregister.

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("../rtps/types.zig");
const content_filter = @import("content_filter.zig");
const filter_mod = @import("filter.zig");
const key_mod = @import("key.zig");
const participant_mod = @import("participant.zig");
const sample_mod = @import("sample.zig");
const status_mod = @import("status.zig");
const waitset_mod = @import("waitset.zig");
const xtypes_mod = @import("xtypes.zig");

pub const Error = error{
    TypeMismatch,
    ValueOutOfRange,
    InvalidValue,
    MissingMember,
    UnsupportedType,
} || cdr.Error;

pub const Kind = enum {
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
    sequence,
    array,
    map_type,
    enum_type,
    union_type,
    struct_type,
};

pub const EnumLiteral = struct {
    name: []const u8,
    value: i64,
};

pub const UnionCase = struct {
    labels: []const i64,
    member: Member,
};

pub const Member = struct {
    name: []const u8,
    type: *const DynamicType,
    /// IDL `@key` annotation. Dynamic endpoints currently do not derive keys.
    key: bool = false,
    /// IDL `@optional` member. XCDR2 writes a presence byte; XCDR1 requires a
    /// value.
    optional: bool = false,
};

pub const DynamicType = struct {
    kind: Kind,
    name: []const u8 = "",
    members: []const Member = &.{},
    /// Element type for sequences and arrays.
    element_type: ?*const DynamicType = null,
    /// Sequence bound; 0 means unbounded.
    bound: u32 = 0,
    /// Fixed array length.
    length: u32 = 0,
    /// Map key and value types.
    key_type: ?*const DynamicType = null,
    value_type: ?*const DynamicType = null,
    /// Map entry bound; 0 means unbounded.
    map_bound: u32 = 0,
    /// Enum literals in declaration order.
    enum_literals: []const EnumLiteral = &.{},
    /// Union discriminator type (an integer or enum type).
    discriminator_type: ?*const DynamicType = null,
    /// Union cases, each with one or more discriminator labels.
    union_cases: []const UnionCase = &.{},
    /// Union member selected for discriminators without an explicit case.
    default_member: ?Member = null,

    pub fn memberIndex(self: *const DynamicType, name: []const u8) ?usize {
        for (self.members, 0..) |member, index| {
            if (std.mem.eql(u8, member.name, name)) return index;
        }
        return null;
    }

    pub fn enumLiteralValue(self: *const DynamicType, name: []const u8) ?i64 {
        for (self.enum_literals) |literal| {
            if (std.mem.eql(u8, literal.name, name)) return literal.value;
        }
        return null;
    }

    pub fn hasKeyMembers(self: *const DynamicType) bool {
        for (self.members) |member| {
            if (member.key) return true;
        }
        return false;
    }
};

pub const boolean_type = DynamicType{ .kind = .boolean, .name = "bool" };
pub const int8_type = DynamicType{ .kind = .int8, .name = "int8" };
pub const uint8_type = DynamicType{ .kind = .uint8, .name = "uint8" };
pub const int16_type = DynamicType{ .kind = .int16, .name = "int16" };
pub const uint16_type = DynamicType{ .kind = .uint16, .name = "uint16" };
pub const int32_type = DynamicType{ .kind = .int32, .name = "int32" };
pub const uint32_type = DynamicType{ .kind = .uint32, .name = "uint32" };
pub const int64_type = DynamicType{ .kind = .int64, .name = "int64" };
pub const uint64_type = DynamicType{ .kind = .uint64, .name = "uint64" };
pub const float32_type = DynamicType{ .kind = .float32, .name = "float32" };
pub const float64_type = DynamicType{ .kind = .float64, .name = "float64" };
pub const float128_type = DynamicType{ .kind = .float128, .name = "float128" };
pub const string_type = DynamicType{ .kind = .string, .name = "string" };
pub const wchar_type = DynamicType{ .kind = .wchar, .name = "wchar" };
pub const wstring_type = DynamicType{ .kind = .wstring, .name = "wstring" };

/// Allocate struct types in an arena. The builder must outlive every writer,
/// reader and value that references a type created by it.
pub const TypeBuilder = struct {
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator) TypeBuilder {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *TypeBuilder) void {
        self.arena.deinit();
    }

    pub fn structType(
        self: *TypeBuilder,
        name: []const u8,
        members: []const Member,
    ) !*const DynamicType {
        const alloc = self.arena.allocator();
        const out = try alloc.create(DynamicType);
        const name_copy = try alloc.dupe(u8, name);
        const member_copies = try alloc.alloc(Member, members.len);
        for (members, 0..) |member, index| {
            member_copies[index] = .{
                .name = try alloc.dupe(u8, member.name),
                .type = member.type,
                .key = member.key,
                .optional = member.optional,
            };
        }
        out.* = .{ .kind = .struct_type, .name = name_copy, .members = member_copies };
        return out;
    }

    /// Allocate a sequence type. `bound` 0 means unbounded.
    pub fn sequenceType(
        self: *TypeBuilder,
        element_type: *const DynamicType,
        bound: u32,
    ) !*const DynamicType {
        const out = try self.arena.allocator().create(DynamicType);
        out.* = .{
            .kind = .sequence,
            .element_type = element_type,
            .bound = bound,
        };
        return out;
    }

    /// Allocate a fixed-length array type.
    pub fn arrayType(
        self: *TypeBuilder,
        element_type: *const DynamicType,
        length: u32,
    ) !*const DynamicType {
        if (length == 0) return error.InvalidValue;
        const out = try self.arena.allocator().create(DynamicType);
        out.* = .{
            .kind = .array,
            .element_type = element_type,
            .length = length,
        };
        return out;
    }

    /// Allocate a map type. `bound` 0 means unbounded.
    pub fn mapType(
        self: *TypeBuilder,
        key_type: *const DynamicType,
        value_type: *const DynamicType,
        bound: u32,
    ) !*const DynamicType {
        const out = try self.arena.allocator().create(DynamicType);
        out.* = .{
            .kind = .map_type,
            .key_type = key_type,
            .value_type = value_type,
            .map_bound = bound,
        };
        return out;
    }

    /// Allocate a wide-string type. `bound` 0 means unbounded.
    pub fn wstringType(self: *TypeBuilder, bound: u32) !*const DynamicType {
        const out = try self.arena.allocator().create(DynamicType);
        out.* = .{ .kind = .wstring, .bound = bound };
        return out;
    }

    /// Allocate an enum type. Literal values must fit the 32-bit CDR
    /// representation used by IDL enums.
    pub fn enumType(
        self: *TypeBuilder,
        name: []const u8,
        literals: []const EnumLiteral,
    ) !*const DynamicType {
        if (literals.len == 0) return error.InvalidValue;
        const alloc = self.arena.allocator();
        const out = try alloc.create(DynamicType);
        const name_copy = try alloc.dupe(u8, name);
        const literal_copies = try alloc.alloc(EnumLiteral, literals.len);
        for (literals, 0..) |literal, index| {
            if (std.math.cast(u32, literal.value) == null) return error.ValueOutOfRange;
            literal_copies[index] = .{
                .name = try alloc.dupe(u8, literal.name),
                .value = literal.value,
            };
        }
        out.* = .{
            .kind = .enum_type,
            .name = name_copy,
            .enum_literals = literal_copies,
        };
        return out;
    }

    /// Allocate a tagged-union type. The discriminator must be an integer or
    /// enum type; labels must be unique across all cases.
    pub fn unionType(
        self: *TypeBuilder,
        name: []const u8,
        discriminator_type: *const DynamicType,
        cases: []const UnionCase,
        default_member: ?Member,
    ) !*const DynamicType {
        switch (discriminator_type.kind) {
            .int8, .uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64, .enum_type => {},
            else => return error.UnsupportedType,
        }
        if (cases.len == 0 and default_member == null) return error.InvalidValue;
        const alloc = self.arena.allocator();
        const out = try alloc.create(DynamicType);
        const name_copy = try alloc.dupe(u8, name);
        const case_copies = try alloc.alloc(UnionCase, cases.len);
        for (cases, 0..) |case, case_index| {
            const labels = try alloc.alloc(i64, case.labels.len);
            @memcpy(labels, case.labels);
            for (labels, 0..) |label, label_index| {
                for (cases[0..case_index]) |previous| {
                    for (previous.labels) |previous_label| {
                        if (previous_label == label) return error.InvalidValue;
                    }
                }
                for (labels[0..label_index]) |previous_label| {
                    if (previous_label == label) return error.InvalidValue;
                }
            }
            case_copies[case_index] = .{
                .labels = labels,
                .member = .{
                    .name = try alloc.dupe(u8, case.member.name),
                    .type = case.member.type,
                    .key = case.member.key,
                },
            };
        }
        var default_copy: ?Member = null;
        if (default_member) |member| {
            default_copy = .{
                .name = try alloc.dupe(u8, member.name),
                .type = member.type,
                .key = member.key,
            };
        }
        out.* = .{
            .kind = .union_type,
            .name = name_copy,
            .discriminator_type = discriminator_type,
            .union_cases = case_copies,
            .default_member = default_copy,
        };
        return out;
    }
};

pub const UnionValue = struct {
    discriminator: i64,
    value: *const Value,
};

pub const MapEntry = struct {
    key: Value,
    value: Value,
};

pub const Value = union(enum) {
    /// Absent optional member.
    none,
    boolean: bool,
    int: i64,
    uint: u64,
    float: f64,
    float128: f128,
    string: []const u8,
    wchar: u16,
    wstring: []const u16,
    sequence: []const Value,
    array_value: []const Value,
    map_value: []const MapEntry,
    enum_value: i64,
    union_value: UnionValue,
    struct_value: []const Value,
};

/// One decoded sample. Strings and nested struct slices point into the arena;
/// call `deinit` when the value is no longer needed.
pub const Data = struct {
    arena: std.heap.ArenaAllocator,
    type: *const DynamicType,
    values: []const Value,
    /// Instance handle reported by the reader (keyed topics only).
    instance_handle: [16]u8 = [_]u8{0} ** 16,
    instance_state: sample_mod.InstanceState = .alive,
    /// Full DDS SampleInfo for this sample.
    info: sample_mod.SampleInfo = .{},

    pub fn deinit(self: *Data) void {
        self.arena.deinit();
    }

    pub fn field(self: *const Data, name: []const u8) ?Value {
        const index = self.type.memberIndex(name) orelse return null;
        if (index >= self.values.len) return null;
        return self.values[index];
    }
};

fn isNone(value: Value) bool {
    return switch (value) {
        .none => true,
        else => false,
    };
}

fn expectInt(value: Value) Error!i64 {
    return switch (value) {
        .int => |number| number,
        else => error.TypeMismatch,
    };
}

fn expectUint(value: Value) Error!u64 {
    return switch (value) {
        .uint => |number| number,
        else => error.TypeMismatch,
    };
}

fn expectFloat(value: Value) Error!f64 {
    return switch (value) {
        .float => |number| number,
        else => error.TypeMismatch,
    };
}

fn expectFloat128(value: Value) Error!f128 {
    return switch (value) {
        .float128 => |number| number,
        else => error.TypeMismatch,
    };
}

fn expectString(value: Value) Error![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => error.TypeMismatch,
    };
}

fn expectWChar(value: Value) Error!u16 {
    return switch (value) {
        .wchar => |code| code,
        else => error.TypeMismatch,
    };
}

fn expectWString(value: Value) Error![]const u16 {
    return switch (value) {
        .wstring => |text| text,
        else => error.TypeMismatch,
    };
}

fn expectEnum(value: Value) Error!i64 {
    return switch (value) {
        .enum_value => |number| number,
        else => error.TypeMismatch,
    };
}

fn expectUnion(value: Value) Error!UnionValue {
    return switch (value) {
        .union_value => |union_value| union_value,
        else => error.TypeMismatch,
    };
}

fn discriminatorValue(kind: Kind, discriminator: i64) Error!Value {
    return switch (kind) {
        .enum_type => .{ .enum_value = discriminator },
        .int8, .int16, .int32, .int64 => .{ .int = discriminator },
        .uint8, .uint16, .uint32, .uint64 => .{
            .uint = std.math.cast(u64, discriminator) orelse return error.ValueOutOfRange,
        },
        else => error.UnsupportedType,
    };
}

fn selectUnionMember(dynamic_type: *const DynamicType, discriminator: i64) ?Member {
    for (dynamic_type.union_cases) |case| {
        for (case.labels) |label| {
            if (label == discriminator) return case.member;
        }
    }
    return dynamic_type.default_member;
}

fn expectSequence(value: Value) Error![]const Value {
    return switch (value) {
        .sequence => |values| values,
        else => error.TypeMismatch,
    };
}

fn expectArray(value: Value) Error![]const Value {
    return switch (value) {
        .array_value => |values| values,
        else => error.TypeMismatch,
    };
}

fn expectMap(value: Value) Error![]const MapEntry {
    return switch (value) {
        .map_value => |entries| entries,
        else => error.TypeMismatch,
    };
}

fn expectStruct(value: Value) Error![]const Value {
    return switch (value) {
        .struct_value => |values| values,
        else => error.TypeMismatch,
    };
}

fn castInt(comptime T: type, value: i64) Error!T {
    return std.math.cast(T, value) orelse error.ValueOutOfRange;
}

fn castUint(comptime T: type, value: u64) Error!T {
    return std.math.cast(T, value) orelse error.ValueOutOfRange;
}

fn castEnum(value: i64) Error!u32 {
    return std.math.cast(u32, value) orelse error.ValueOutOfRange;
}

fn elementIsPrimitive(element_type: *const DynamicType, profile: cdr.CollectionProfile) bool {
    return switch (element_type.kind) {
        .boolean, .int8, .uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64, .float32, .float64, .float128, .wchar => true,
        .enum_type => profile == .fast_cdr_2,
        else => false,
    };
}

fn minimumElementSize(dynamic_type: *const DynamicType, version: cdr.Version, profile: cdr.CollectionProfile, depth: usize) usize {
    if (depth > 64) return 0;
    return switch (dynamic_type.kind) {
        .boolean, .int8, .uint8 => 1,
        .int16, .uint16, .wchar => 2,
        .int32, .uint32, .float32, .enum_type => 4,
        .int64, .uint64, .float64 => 8,
        .float128 => 16,
        .string => 5,
        .wstring => 4,
        .sequence => 4 + (if (version == .v2 and !elementIsPrimitive(dynamic_type.element_type.?, profile)) @as(usize, 4) else 0),
        .map_type => 4 + (if (version == .v2 and mapHasDelimiter(dynamic_type.key_type.?, dynamic_type.value_type.?, profile)) @as(usize, 4) else 0),
        .array => dynamic_type.length * minimumElementSize(dynamic_type.element_type.?, version, profile, depth + 1) + (if (version == .v2 and arrayHasDelimiter(dynamic_type.element_type.?, profile)) @as(usize, 4) else 0),
        .struct_type => blk: {
            var size: usize = 0;
            for (dynamic_type.members) |member| size += if (member.optional and version == .v2) 1 else minimumElementSize(member.type, version, profile, depth + 1);
            break :blk size;
        },
        .union_type => minimumElementSize(dynamic_type.discriminator_type.?, version, profile, depth + 1),
    };
}

fn arrayHasDelimiter(element_type: *const DynamicType, profile: cdr.CollectionProfile) bool {
    if (element_type.kind == .array) return arrayHasDelimiter(element_type.element_type orelse return true, profile);
    return !elementIsPrimitive(element_type, profile);
}

fn mapHasDelimiter(key: *const DynamicType, value: *const DynamicType, profile: cdr.CollectionProfile) bool {
    if (profile == .fast_cdr_2) return !elementIsPrimitive(value, profile);
    return !elementIsPrimitive(key, profile) or !elementIsPrimitive(value, profile);
}

fn encodeArrayElements(enc: *cdr.Encoder, dynamic_type: *const DynamicType, value: Value) Error!void {
    const values = try expectArray(value);
    if (values.len != dynamic_type.length) return error.InvalidValue;
    const element_type = dynamic_type.element_type orelse return error.InvalidValue;
    for (values) |element| {
        if (element_type.kind == .array) try encodeArrayElements(enc, element_type, element) else try encodeValue(enc, element_type, element);
    }
}

fn decodeArrayElements(dec: *cdr.Decoder, alloc: std.mem.Allocator, dynamic_type: *const DynamicType) Error!Value {
    const element_type = dynamic_type.element_type orelse return error.InvalidValue;
    const values = try alloc.alloc(Value, dynamic_type.length);
    for (values) |*element| {
        element.* = if (element_type.kind == .array) try decodeArrayElements(dec, alloc, element_type) else try decodeValue(dec, alloc, element_type);
    }
    return .{ .array_value = values };
}

pub fn encodeValue(enc: *cdr.Encoder, dynamic_type: *const DynamicType, value: Value) Error!void {
    switch (dynamic_type.kind) {
        .boolean => try enc.writeBool(switch (value) {
            .boolean => |flag| flag,
            else => return error.TypeMismatch,
        }),
        .int8 => try enc.writeI8(try castInt(i8, try expectInt(value))),
        .uint8 => try enc.writeU8(try castUint(u8, try expectUint(value))),
        .int16 => try enc.writeI16(try castInt(i16, try expectInt(value))),
        .uint16 => try enc.writeU16(try castUint(u16, try expectUint(value))),
        .int32 => try enc.writeI32(try castInt(i32, try expectInt(value))),
        .uint32 => try enc.writeU32(try castUint(u32, try expectUint(value))),
        .int64 => try enc.writeI64(try expectInt(value)),
        .uint64 => try enc.writeU64(try expectUint(value)),
        .float32 => try enc.writeF32(@floatCast(try expectFloat(value))),
        .float64 => try enc.writeF64(try expectFloat(value)),
        .float128 => try enc.writeF128(try expectFloat128(value)),
        .string => try enc.writeString(try expectString(value)),
        .wchar => try enc.writeWChar(try expectWChar(value)),
        .wstring => {
            const text = try expectWString(value);
            if (dynamic_type.bound != 0 and text.len > dynamic_type.bound) return error.ValueOutOfRange;
            try enc.writeWString(text);
        },
        .enum_type => try enc.writeU32(try castEnum(try expectEnum(value))),
        .union_type => {
            const union_value = try expectUnion(value);
            const discriminator_type = dynamic_type.discriminator_type orelse return error.InvalidValue;
            try encodeValue(
                enc,
                discriminator_type,
                try discriminatorValue(discriminator_type.kind, union_value.discriminator),
            );
            const member = selectUnionMember(dynamic_type, union_value.discriminator) orelse
                return error.InvalidValue;
            try encodeValue(enc, member.type, union_value.value.*);
        },
        .sequence => {
            const values = try expectSequence(value);
            if (dynamic_type.bound != 0 and values.len > dynamic_type.bound) return error.ValueOutOfRange;
            const element_type = dynamic_type.element_type orelse return error.InvalidValue;
            if (values.len > std.math.maxInt(u32)) return error.ValueOutOfRange;
            const header = try cdr.framing.beginWrite(enc, enc.version == .v2 and !elementIsPrimitive(element_type, enc.collection_profile));
            try enc.writeU32(@intCast(values.len));
            for (values) |element| try encodeValue(enc, element_type, element);
            try cdr.framing.endWrite(enc, header);
        },
        .array => {
            const element_type = dynamic_type.element_type orelse return error.InvalidValue;
            const header = try cdr.framing.beginWrite(enc, enc.version == .v2 and arrayHasDelimiter(element_type, enc.collection_profile));
            try encodeArrayElements(enc, dynamic_type, value);
            try cdr.framing.endWrite(enc, header);
        },
        .map_type => {
            const entries = try expectMap(value);
            if (dynamic_type.map_bound != 0 and entries.len > dynamic_type.map_bound) return error.ValueOutOfRange;
            const key_type = dynamic_type.key_type orelse return error.InvalidValue;
            const value_type = dynamic_type.value_type orelse return error.InvalidValue;
            if (entries.len > std.math.maxInt(u32)) return error.ValueOutOfRange;
            const header = try cdr.framing.beginWrite(enc, enc.version == .v2 and mapHasDelimiter(key_type, value_type, enc.collection_profile));
            try enc.writeU32(@intCast(entries.len));
            for (entries) |entry| {
                try encodeValue(enc, key_type, entry.key);
                try encodeValue(enc, value_type, entry.value);
            }
            try cdr.framing.endWrite(enc, header);
        },
        .struct_type => {
            const values = try expectStruct(value);
            if (values.len != dynamic_type.members.len) return error.InvalidValue;
            for (dynamic_type.members, values) |member, member_value| {
                if (member.optional) {
                    if (enc.version == .v2) {
                        const present = !isNone(member_value);
                        try enc.writeBool(present);
                        if (present) try encodeValue(enc, member.type, member_value);
                    } else {
                        // XCDR1 cannot represent an absent optional member.
                        if (isNone(member_value)) return error.InvalidValue;
                        try encodeValue(enc, member.type, member_value);
                    }
                } else {
                    if (isNone(member_value)) return error.TypeMismatch;
                    try encodeValue(enc, member.type, member_value);
                }
            }
        },
    }
}

fn decodeValue(
    dec: *cdr.Decoder,
    alloc: std.mem.Allocator,
    dynamic_type: *const DynamicType,
) Error!Value {
    return switch (dynamic_type.kind) {
        .boolean => .{ .boolean = try dec.readBool() },
        .int8 => .{ .int = try dec.readI8() },
        .uint8 => .{ .uint = try dec.readU8() },
        .int16 => .{ .int = try dec.readI16() },
        .uint16 => .{ .uint = try dec.readU16() },
        .int32 => .{ .int = try dec.readI32() },
        .uint32 => .{ .uint = try dec.readU32() },
        .int64 => .{ .int = try dec.readI64() },
        .uint64 => .{ .uint = try dec.readU64() },
        .float32 => .{ .float = try dec.readF32() },
        .float64 => .{ .float = try dec.readF64() },
        .float128 => .{ .float128 = try dec.readF128() },
        .string => .{ .string = try alloc.dupe(u8, try dec.readString()) },
        .wchar => .{ .wchar = try dec.readWChar() },
        .wstring => .{ .wstring = try dec.readWStringAlloc(alloc) },
        .enum_type => .{ .enum_value = @intCast(try dec.readU32()) },
        .union_type => blk: {
            const discriminator_type = dynamic_type.discriminator_type orelse return error.InvalidValue;
            const discriminator = switch (try decodeValue(dec, alloc, discriminator_type)) {
                .int => |number| number,
                .uint => |number| std.math.cast(i64, number) orelse return error.InvalidValue,
                .enum_value => |number| number,
                else => return error.InvalidValue,
            };
            const member = selectUnionMember(dynamic_type, discriminator) orelse
                return error.InvalidValue;
            const payload = try alloc.create(Value);
            payload.* = try decodeValue(dec, alloc, member.type);
            break :blk .{ .union_value = .{ .discriminator = discriminator, .value = payload } };
        },
        .sequence => blk: {
            const element_type = dynamic_type.element_type orelse return error.InvalidValue;
            const frame = try cdr.framing.Frame.enter(dec, dec.version == .v2 and !elementIsPrimitive(element_type, dec.collection_profile));
            defer frame.restore(dec);
            const len = try dec.readU32();
            if (dynamic_type.bound != 0 and len > dynamic_type.bound) return error.InvalidValue;
            const minimum = minimumElementSize(element_type, dec.version, dec.collection_profile, 0);
            if (minimum != 0 and len > dec.remaining() / minimum) return error.EndOfBuffer;
            const values = try alloc.alloc(Value, len);
            for (values) |*element| element.* = try decodeValue(dec, alloc, element_type);
            try frame.finish(dec);
            break :blk .{ .sequence = values };
        },
        .array => blk: {
            const element_type = dynamic_type.element_type orelse return error.InvalidValue;
            const frame = try cdr.framing.Frame.enter(dec, dec.version == .v2 and arrayHasDelimiter(element_type, dec.collection_profile));
            defer frame.restore(dec);
            const value = try decodeArrayElements(dec, alloc, dynamic_type);
            try frame.finish(dec);
            break :blk value;
        },
        .map_type => blk: {
            const key_type = dynamic_type.key_type orelse return error.InvalidValue;
            const value_type = dynamic_type.value_type orelse return error.InvalidValue;
            const frame = try cdr.framing.Frame.enter(dec, dec.version == .v2 and mapHasDelimiter(key_type, value_type, dec.collection_profile));
            defer frame.restore(dec);
            const len = try dec.readU32();
            if (dynamic_type.map_bound != 0 and len > dynamic_type.map_bound) return error.InvalidValue;
            const minimum = minimumElementSize(key_type, dec.version, dec.collection_profile, 0) + minimumElementSize(value_type, dec.version, dec.collection_profile, 0);
            if (minimum != 0 and len > dec.remaining() / minimum) return error.EndOfBuffer;
            const entries = try alloc.alloc(MapEntry, len);
            for (entries) |*entry| {
                entry.key = try decodeValue(dec, alloc, key_type);
                entry.value = try decodeValue(dec, alloc, value_type);
            }
            try frame.finish(dec);
            break :blk .{ .map_value = entries };
        },
        .struct_type => blk: {
            const values = try alloc.alloc(Value, dynamic_type.members.len);
            for (dynamic_type.members, 0..) |member, index| {
                if (member.optional and dec.version == .v2) {
                    values[index] = if (try dec.readBool())
                        try decodeValue(dec, alloc, member.type)
                    else
                        .none;
                } else {
                    values[index] = try decodeValue(dec, alloc, member.type);
                }
            }
            break :blk .{ .struct_value = values };
        },
    };
}

/// Encode a top-level struct value, including the 4-byte encapsulation
/// header. `buf` is cleared first.
pub fn encode(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), dynamic_type: *const DynamicType, value: Value, representation: cdr.RepresentationIdentifier) Error!void {
    return encodeWithProfile(gpa, buf, dynamic_type, value, representation, .standard);
}

pub fn decode(gpa: std.mem.Allocator, dynamic_type: *const DynamicType, payload: []const u8) Error!Data {
    return decodeWithProfile(gpa, dynamic_type, payload, .standard);
}

pub fn encodeWithProfile(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    dynamic_type: *const DynamicType,
    value: Value,
    representation: cdr.RepresentationIdentifier,
    profile: cdr.CollectionProfile,
) Error!void {
    if (dynamic_type.kind != .struct_type) return error.UnsupportedType;
    buf.clearRetainingCapacity();
    var enc = try cdr.beginEncapsulated(gpa, buf, representation);
    enc.collection_profile = profile;
    try encodeValue(&enc, dynamic_type, value);
}

/// Decode a top-level struct value from an encapsulated payload.
pub fn decodeWithProfile(
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
    payload: []const u8,
    profile: cdr.CollectionProfile,
) Error!Data {
    if (dynamic_type.kind != .struct_type) return error.UnsupportedType;
    const header = try cdr.parseEncapsulation(payload);
    var dec = cdr.Decoder.initWithVersion(
        payload[cdr.ENCAPSULATION_SIZE..],
        header.representation.endian(),
        header.representation.version(),
    );
    dec.collection_profile = profile;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const value = try decodeValue(&dec, arena.allocator(), dynamic_type);
    const values = try expectStruct(value);
    return .{ .arena = arena, .type = dynamic_type, .values = values };
}

/// Serialize only the key members of a top-level struct value with big-endian
/// CDR (no encapsulation header), matching the DDS KeyHash input.
pub fn serializeKey(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    dynamic_type: *const DynamicType,
    value: Value,
) Error!void {
    const values = try expectStruct(value);
    if (values.len != dynamic_type.members.len) return error.InvalidValue;
    out.clearRetainingCapacity();
    var enc = cdr.Encoder.init(gpa, out, .big);
    var found = false;
    for (dynamic_type.members, values) |member, member_value| {
        if (!member.key) continue;
        if (isNone(member_value)) return error.InvalidValue;
        try encodeValue(&enc, member.type, member_value);
        found = true;
    }
    if (!found) return error.UnsupportedType;
}

/// Compute the DDS 16-byte KeyHash for a dynamic value.
pub fn keyHash(
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
    value: Value,
) Error![16]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try serializeKey(gpa, &buf, dynamic_type, value);
    return key_mod.hashBytes(buf.items);
}

/// Type-appropriate zero value, used to fill non-key members returned by
/// `getKeyValue`.
fn defaultValue(alloc: std.mem.Allocator, dynamic_type: *const DynamicType) Error!Value {
    return switch (dynamic_type.kind) {
        .boolean => .{ .boolean = false },
        .int8, .int16, .int32, .int64 => .{ .int = 0 },
        .uint8, .uint16, .uint32, .uint64 => .{ .uint = 0 },
        .float32, .float64 => .{ .float = 0 },
        .float128 => .{ .float128 = 0 },
        .string => .{ .string = "" },
        .wchar => .{ .wchar = 0 },
        .wstring => .{ .wstring = &.{} },
        .sequence => .{ .sequence = &.{} },
        .array => blk: {
            const element_type = dynamic_type.element_type orelse return error.InvalidValue;
            const values = try alloc.alloc(Value, dynamic_type.length);
            for (values) |*value| value.* = try defaultValue(alloc, element_type);
            break :blk .{ .array_value = values };
        },
        .map_type => .{ .map_value = &.{} },
        .enum_type => .{ .enum_value = 0 },
        .union_type => blk: {
            if (dynamic_type.union_cases.len > 0) {
                const case = dynamic_type.union_cases[0];
                const label = if (case.labels.len > 0) case.labels[0] else 0;
                const payload = try alloc.create(Value);
                payload.* = try defaultValue(alloc, case.member.type);
                break :blk .{ .union_value = .{ .discriminator = label, .value = payload } };
            }
            if (dynamic_type.default_member) |member| {
                const payload = try alloc.create(Value);
                payload.* = try defaultValue(alloc, member.type);
                break :blk .{ .union_value = .{ .discriminator = 0, .value = payload } };
            }
            return error.InvalidValue;
        },
        .struct_type => blk: {
            const values = try alloc.alloc(Value, dynamic_type.members.len);
            for (dynamic_type.members, 0..) |member, index| {
                values[index] = if (member.optional) .none else try defaultValue(alloc, member.type);
            }
            break :blk .{ .struct_value = values };
        },
    };
}

fn decodeKeyValue(
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
    key_bytes: []const u8,
) Error!Data {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    var dec = cdr.Decoder.init(key_bytes, .big);
    const values = try alloc.alloc(Value, dynamic_type.members.len);
    for (dynamic_type.members, 0..) |member, index| {
        values[index] = if (member.key)
            try decodeValue(&dec, alloc, member.type)
        else if (member.optional)
            .none
        else
            try defaultValue(alloc, member.type);
    }
    return .{ .arena = arena, .type = dynamic_type, .values = values };
}

const WriterFilterEntry = struct {
    expression: filter_mod.DynamicExpression,
    signature: [16]u8,
};

const WriterFilterContext = struct {
    gpa: std.mem.Allocator,
    mutex: participant_mod.SpinLock = .{},
    entries: std.AutoHashMapUnmanaged(types.Guid, *WriterFilterEntry) = .empty,
    has_filters: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn writerFilterCallback(
    context: ?*anyopaque,
    reader: types.Guid,
    property: ?content_filter.Property,
) void {
    const ctx: *WriterFilterContext = @ptrCast(@alignCast(context.?));
    ctx.mutex.lock();
    defer ctx.mutex.unlock();
    defer ctx.has_filters.store(ctx.entries.count() != 0, .release);
    if (ctx.entries.fetchRemove(reader)) |old| {
        old.value.expression.deinit();
        ctx.gpa.destroy(old.value);
    }
    const prop = property orelse return;
    if (prop.filter_expression.len == 0) return;
    const entry = ctx.gpa.create(WriterFilterEntry) catch return;
    entry.expression = filter_mod.DynamicExpression.initWithParams(
        ctx.gpa,
        prop.filter_expression,
        prop.expression_parameters,
    ) catch {
        ctx.gpa.destroy(entry);
        return;
    };
    entry.signature = content_filter.signature(prop);
    ctx.entries.put(ctx.gpa, reader, entry) catch {
        entry.expression.deinit();
        ctx.gpa.destroy(entry);
    };
}

const CollectedTypes = struct {
    types: std.ArrayListUnmanaged(xtypes_mod.RuntimeType) = .empty,
    members: std.ArrayListUnmanaged([]xtypes_mod.RuntimeMember) = .empty,
    enums: std.ArrayListUnmanaged([]xtypes_mod.RuntimeEnumLiteral) = .empty,
    unions: std.ArrayListUnmanaged([]xtypes_mod.RuntimeUnionCase) = .empty,
    union_labels: std.ArrayListUnmanaged([]i32) = .empty,
    pointers: std.ArrayListUnmanaged(*const DynamicType) = .empty,

    fn deinit(self: *CollectedTypes, gpa: std.mem.Allocator) void {
        for (self.members.items) |members| gpa.free(members);
        for (self.enums.items) |literals| gpa.free(literals);
        for (self.unions.items) |cases| gpa.free(cases);
        for (self.union_labels.items) |labels| gpa.free(labels);
        self.members.deinit(gpa);
        self.enums.deinit(gpa);
        self.unions.deinit(gpa);
        self.union_labels.deinit(gpa);
        self.types.deinit(gpa);
        self.pointers.deinit(gpa);
    }
};

fn mapRuntimeKind(kind: Kind) ?xtypes_mod.RuntimeKind {
    return switch (kind) {
        .boolean => .boolean,
        .int8 => .int8,
        .uint8 => .uint8,
        .int16 => .int16,
        .uint16 => .uint16,
        .int32 => .int32,
        .uint32 => .uint32,
        .int64 => .int64,
        .uint64 => .uint64,
        .float32 => .float32,
        .float64 => .float64,
        .float128 => .float128,
        .string => .string,
        .wchar => .wchar,
        .wstring => .wstring,
        else => null,
    };
}

fn enumLiteralLessThan(
    _: void,
    lhs: xtypes_mod.RuntimeEnumLiteral,
    rhs: xtypes_mod.RuntimeEnumLiteral,
) bool {
    return lhs.value < rhs.value;
}

fn collectEnum(
    ctx: *CollectedTypes,
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
) CollectError!usize {
    const literals = try gpa.alloc(xtypes_mod.RuntimeEnumLiteral, dynamic_type.enum_literals.len);
    errdefer gpa.free(literals);
    for (dynamic_type.enum_literals, 0..) |literal, index| {
        literals[index] = .{
            .name = literal.name,
            .value = std.math.cast(i32, literal.value) orelse return error.UnsupportedType,
        };
    }
    std.mem.sort(xtypes_mod.RuntimeEnumLiteral, literals, {}, enumLiteralLessThan);
    const type_index = ctx.types.items.len;
    try ctx.types.append(gpa, .{ .enum_type = .{
        .name = dynamic_type.name,
        .literals = literals,
        .bit_bound = 32,
    } });
    try ctx.enums.append(gpa, literals);
    try ctx.pointers.append(gpa, dynamic_type);
    return type_index;
}

const CollectError = error{ OutOfMemory, UnsupportedType };

const TypeRef = struct {
    kind: xtypes_mod.RuntimeKind,
    nested: ?usize = null,
};

fn collectTypeRef(
    ctx: *CollectedTypes,
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
) CollectError!TypeRef {
    return switch (dynamic_type.kind) {
        .struct_type, .enum_type, .union_type => .{
            .kind = switch (dynamic_type.kind) {
                .enum_type => .enum_type,
                .union_type => .union_type,
                else => .struct_type,
            },
            .nested = try collectType(ctx, gpa, dynamic_type),
        },
        else => .{ .kind = mapRuntimeKind(dynamic_type.kind) orelse return error.UnsupportedType },
    };
}

fn collectUnion(
    ctx: *CollectedTypes,
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
) CollectError!usize {
    const discriminator_type = dynamic_type.discriminator_type orelse return error.UnsupportedType;
    const discriminator = try collectTypeRef(ctx, gpa, discriminator_type);
    const has_default = dynamic_type.default_member != null;
    const cases = try gpa.alloc(
        xtypes_mod.RuntimeUnionCase,
        dynamic_type.union_cases.len + @intFromBool(has_default),
    );
    errdefer gpa.free(cases);
    var case_index: usize = 0;
    for (dynamic_type.union_cases) |case| {
        const member = try collectTypeRef(ctx, gpa, case.member.type);
        const labels = try gpa.alloc(i32, case.labels.len);
        errdefer gpa.free(labels);
        for (case.labels, 0..) |label, index| {
            labels[index] = std.math.cast(i32, label) orelse return error.UnsupportedType;
        }
        try ctx.union_labels.append(gpa, labels);
        cases[case_index] = .{
            .name = case.member.name,
            .labels = labels,
            .member_kind = member.kind,
            .member_nested = member.nested,
        };
        case_index += 1;
    }
    if (dynamic_type.default_member) |member| {
        const member_ref = try collectTypeRef(ctx, gpa, member.type);
        cases[case_index] = .{
            .name = member.name,
            .labels = &.{},
            .member_kind = member_ref.kind,
            .member_nested = member_ref.nested,
        };
        case_index += 1;
    }
    const type_index = ctx.types.items.len;
    try ctx.types.append(gpa, .{ .union_type = .{
        .name = dynamic_type.name,
        .discriminator_kind = discriminator.kind,
        .discriminator_nested = discriminator.nested,
        .cases = cases,
    } });
    try ctx.unions.append(gpa, cases);
    try ctx.pointers.append(gpa, dynamic_type);
    return type_index;
}

fn collectMember(
    ctx: *CollectedTypes,
    gpa: std.mem.Allocator,
    member: Member,
) CollectError!xtypes_mod.RuntimeMember {
    var out = xtypes_mod.RuntimeMember{
        .name = member.name,
        .kind = .boolean,
        .key = member.key,
        .optional = member.optional,
    };
    switch (member.type.kind) {
        .sequence => {
            const element_type = member.type.element_type orelse return error.UnsupportedType;
            const element = try collectTypeRef(ctx, gpa, element_type);
            out.kind = .sequence;
            out.element_kind = element.kind;
            out.element_nested = element.nested;
            out.bound = member.type.bound;
        },
        .array => {
            const element_type = member.type.element_type orelse return error.UnsupportedType;
            const element = try collectTypeRef(ctx, gpa, element_type);
            out.kind = .array;
            out.element_kind = element.kind;
            out.element_nested = element.nested;
            out.array_length = member.type.length;
        },
        .map_type => {
            const key_type = member.type.key_type orelse return error.UnsupportedType;
            const value_type = member.type.value_type orelse return error.UnsupportedType;
            const key = try collectTypeRef(ctx, gpa, key_type);
            const value = try collectTypeRef(ctx, gpa, value_type);
            out.kind = .map_type;
            out.key_kind = key.kind;
            out.key_nested = key.nested;
            out.value_kind = value.kind;
            out.value_nested = value.nested;
            out.bound = member.type.map_bound;
        },
        else => {
            const ref = try collectTypeRef(ctx, gpa, member.type);
            out.kind = ref.kind;
            out.nested = ref.nested;
            out.bound = member.type.bound;
        },
    }
    return out;
}

/// Collect a dynamic type graph in dependency order (nested types first).
fn collectType(
    ctx: *CollectedTypes,
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
) CollectError!usize {
    for (ctx.pointers.items, 0..) |existing, index| {
        if (existing == dynamic_type) return index;
    }
    switch (dynamic_type.kind) {
        .enum_type => return collectEnum(ctx, gpa, dynamic_type),
        .union_type => return collectUnion(ctx, gpa, dynamic_type),
        .struct_type => {},
        else => return error.UnsupportedType,
    }
    const members = try gpa.alloc(xtypes_mod.RuntimeMember, dynamic_type.members.len);
    errdefer gpa.free(members);
    for (dynamic_type.members, 0..) |member, index| {
        members[index] = try collectMember(ctx, gpa, member);
    }
    const type_index = ctx.types.items.len;
    try ctx.types.append(gpa, .{ .struct_type = .{
        .name = dynamic_type.name,
        .members = members,
    } });
    try ctx.members.append(gpa, members);
    try ctx.pointers.append(gpa, dynamic_type);
    return type_index;
}

/// Build TypeInformation for a dynamic struct graph. Nested structs and enums
/// are included as dependencies; collection/union members fall back to
/// type-name matching by returning null.
fn buildTypeInfo(
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
    type_name: []const u8,
) !?xtypes_mod.Owned {
    if (dynamic_type.kind != .struct_type) return null;
    var ctx = CollectedTypes{};
    defer ctx.deinit(gpa);
    const root = collectType(&ctx, gpa, dynamic_type) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    ctx.types.items[root].struct_type.name = type_name;
    return xtypes_mod.buildRuntimeOwned(gpa, ctx.types.items);
}

pub const Writer = struct {
    participant: *participant_mod.Participant,
    local: *participant_mod.LocalWriter,
    dynamic_type: *const DynamicType,
    scratch: std.ArrayList(u8) = .empty,
    representation: cdr.RepresentationIdentifier = .cdr_le,
    collection_profile: cdr.CollectionProfile = .standard,
    keyed: bool = false,
    filter_context: ?*WriterFilterContext = null,

    pub fn init(
        participant: *participant_mod.Participant,
        topic_name: []const u8,
        type_name: []const u8,
        dynamic_type: *const DynamicType,
        options: participant_mod.WriterOptions,
    ) !Writer {
        if (dynamic_type.kind != .struct_type) return error.UnsupportedType;
        const keyed = dynamic_type.hasKeyMembers();
        var type_owned = try buildTypeInfo(participant.gpa, dynamic_type, type_name);
        defer if (type_owned) |*owned| owned.deinit(participant.gpa);
        var opts = options;
        // Flat structs advertise runtime TypeInformation; other dynamic types
        // fall back to type-name matching. Key members use the DDS KeyHash.
        opts.type_info = if (type_owned) |*owned| owned.registration() else null;
        opts.with_key = keyed;
        const representation: cdr.RepresentationIdentifier =
            if (options.qos.data_representation == 2) .cdr2_le else .cdr_le;
        const local = try participant.createWriter(topic_name, type_name, opts);
        const filter_context = participant.gpa.create(WriterFilterContext) catch |err| {
            participant.destroyWriter(local);
            return err;
        };
        filter_context.* = .{ .gpa = participant.gpa };
        local.setContentFilterCallback(filter_context, writerFilterCallback);
        return .{
            .participant = participant,
            .local = local,
            .dynamic_type = dynamic_type,
            .representation = representation,
            .collection_profile = options.collection_profile,
            .keyed = keyed,
            .filter_context = filter_context,
        };
    }

    pub fn deinit(self: *Writer) void {
        if (self.filter_context) |ctx| {
            self.local.setContentFilterCallback(null, null);
            ctx.mutex.lock();
            var it = ctx.entries.valueIterator();
            while (it.next()) |entry| {
                entry.*.expression.deinit();
                ctx.gpa.destroy(entry.*);
            }
            ctx.entries.deinit(ctx.gpa);
            ctx.mutex.unlock();
            ctx.gpa.destroy(ctx);
            self.filter_context = null;
        }
        self.scratch.deinit(self.participant.gpa);
        self.participant.destroyWriter(self.local);
    }

    /// Encode PID_CONTENT_FILTER_INFO for `value` against every matched
    /// remote reader filter. Returns false when there are no filters.
    fn filterInfoFor(self: *Writer, value: Value, info_buf: *std.ArrayList(u8)) !bool {
        const ctx = self.filter_context orelse return false;
        if (!ctx.has_filters.load(.acquire)) return false;
        const values = try expectStruct(value);
        if (values.len != self.dynamic_type.members.len) return error.InvalidValue;
        ctx.mutex.lock();
        defer ctx.mutex.unlock();
        var signatures: [64][16]u8 = undefined;
        var results: [64]bool = undefined;
        var count: usize = 0;
        const filter_ctx = FilterContext{ .dynamic_type = self.dynamic_type, .values = values };
        var it = ctx.entries.valueIterator();
        while (it.next()) |entry| {
            if (count == signatures.len) break;
            signatures[count] = entry.*.signature;
            results[count] = entry.*.expression.matches(.{ .context = &filter_ctx, .get = filterField });
            count += 1;
        }
        if (count == 0) return false;
        try content_filter.encodeFilterInfo(
            self.participant.gpa,
            info_buf,
            signatures[0..count],
            results[0..count],
            .little,
        );
        return true;
    }

    pub fn write(self: *Writer, value: Value) !void {
        try encodeWithProfile(
            self.participant.gpa,
            &self.scratch,
            self.dynamic_type,
            value,
            self.representation,
            self.collection_profile,
        );
        var info_buf: std.ArrayList(u8) = .empty;
        defer info_buf.deinit(self.participant.gpa);
        const has_info = try self.filterInfoFor(value, &info_buf);
        if (self.keyed) {
            const hash = try keyHash(self.participant.gpa, self.dynamic_type, value);
            if (has_info) {
                try self.local.writeKeyedWithFilterInfo(self.scratch.items, hash, info_buf.items, .{});
            } else {
                try self.local.writeKeyed(self.scratch.items, hash);
            }
        } else if (has_info) {
            try self.local.writeWithFilterInfo(self.scratch.items, info_buf.items, .{});
        } else {
            try self.local.write(self.scratch.items);
        }
    }

    /// DDS `dispose`: mark the instance identified by the value's key members
    /// as disposed.
    pub fn dispose(self: *Writer, value: Value) !void {
        if (!self.keyed) return error.UnsupportedType;
        const gpa = self.participant.gpa;
        var key_buf: std.ArrayList(u8) = .empty;
        defer key_buf.deinit(gpa);
        try serializeKey(gpa, &key_buf, self.dynamic_type, value);
        try self.local.writeDispose(key_buf.items, key_mod.hashBytes(key_buf.items));
    }

    /// DDS `unregister`: unregister the instance, honoring
    /// `autodispose_unregistered_instances`.
    pub fn unregister(self: *Writer, value: Value) !void {
        if (!self.keyed) return error.UnsupportedType;
        const gpa = self.participant.gpa;
        var key_buf: std.ArrayList(u8) = .empty;
        defer key_buf.deinit(gpa);
        try serializeKey(gpa, &key_buf, self.dynamic_type, value);
        const hash = key_mod.hashBytes(key_buf.items);
        if (self.local.qos.writer_data_lifecycle.autodispose_unregistered_instances) {
            try self.local.writeDispose(key_buf.items, hash);
        }
        try self.local.writeUnregister(key_buf.items, hash);
    }

    /// DDS `lookup_instance`: compute the instance handle for a key value.
    pub fn lookupInstance(self: *Writer, value: Value) ![16]u8 {
        if (!self.keyed) return error.UnsupportedType;
        return keyHash(self.participant.gpa, self.dynamic_type, value);
    }

    /// DDS `write_w_timestamp`: write with an explicit RTPS source timestamp.
    pub fn writeAt(self: *Writer, value: Value, timestamp: types.Timestamp) !void {
        const previous = self.local.sourceTimestamp();
        self.local.setSourceTimestamp(timestamp);
        defer self.local.setSourceTimestamp(previous);
        try self.write(value);
    }

    /// DDS `dispose_w_timestamp`.
    pub fn disposeAt(self: *Writer, value: Value, timestamp: types.Timestamp) !void {
        const previous = self.local.sourceTimestamp();
        self.local.setSourceTimestamp(timestamp);
        defer self.local.setSourceTimestamp(previous);
        try self.dispose(value);
    }

    /// DDS `unregister_instance_w_timestamp`.
    pub fn unregisterAt(self: *Writer, value: Value, timestamp: types.Timestamp) !void {
        const previous = self.local.sourceTimestamp();
        self.local.setSourceTimestamp(timestamp);
        defer self.local.setSourceTimestamp(previous);
        try self.unregister(value);
    }

    /// DDS `get_matched_subscriptions`: GUIDs of matched remote readers.
    pub fn matchedSubscriptionGuids(self: *Writer, gpa: std.mem.Allocator) ![]types.Guid {
        return self.local.matchedSubscriptionGuids(gpa);
    }

    /// Discovered data for every matched remote reader. Release with
    /// `Participant.freeEndpointSnapshot`.
    pub fn matchedSubscriptions(self: *Writer, gpa: std.mem.Allocator) ![]participant_mod.RemoteEndpointInfo {
        return self.participant.matchedSubscriptionInfos(self.local, gpa);
    }

    /// DDS `get_matched_subscription_data`.
    pub fn getMatchedSubscriptionData(
        self: *Writer,
        gpa: std.mem.Allocator,
        guid: types.Guid,
    ) !?participant_mod.RemoteEndpointInfo {
        return self.participant.matchedSubscriptionInfo(self.local, gpa, guid);
    }

    pub fn getPublicationMatchedStatus(self: *Writer) status_mod.MatchedStatus {
        return self.local.getPublicationMatchedStatus();
    }

    pub fn getOfferedDeadlineMissedStatus(self: *Writer) status_mod.DeadlineMissedStatus {
        return self.local.getOfferedDeadlineMissedStatus();
    }

    pub fn getOfferedIncompatibleQosStatus(self: *Writer) status_mod.IncompatibleQosStatus {
        return self.local.getOfferedIncompatibleQosStatus();
    }

    pub fn getLivelinessLostStatus(self: *Writer) status_mod.CountStatus {
        return self.local.getLivelinessLostStatus();
    }

    pub fn getDataWriterCacheStatus(self: *Writer) status_mod.DataWriterCacheStatus {
        return self.local.getDataWriterCacheStatus();
    }

    pub fn waitForAcknowledgments(self: *Writer, timeout_ms: i32) !bool {
        return self.local.waitForAcknowledgments(timeout_ms);
    }

    pub fn instanceHandle(self: *Writer) [16]u8 {
        return self.local.instanceHandle();
    }

    pub fn enable(self: *Writer) !void {
        return self.local.enable();
    }
};

const FilterContext = struct {
    dynamic_type: *const DynamicType,
    values: []const Value,
};

fn valueToField(value: Value) ?filter_mod.FieldValue {
    return switch (value) {
        .int => |number| .{ .int = number },
        .uint => |number| .{ .int = @intCast(number) },
        .float => |number| .{ .float = number },
        .boolean => |flag| .{ .boolean = flag },
        .string => |text| .{ .string = text },
        .enum_value => |number| .{ .int = number },
        else => null,
    };
}

fn filterField(context: *const anyopaque, name: []const u8) ?filter_mod.FieldValue {
    const ctx: *const FilterContext = @ptrCast(@alignCast(context));
    const index = ctx.dynamic_type.memberIndex(name) orelse return null;
    if (index >= ctx.values.len) return null;
    return valueToField(ctx.values[index]);
}

const FilterSlot = struct {
    gpa: std.mem.Allocator,
    dynamic_type: *const DynamicType,
    cft: *participant_mod.ContentFilteredTopic,
    collection_profile: cdr.CollectionProfile = .standard,
    expression: filter_mod.DynamicExpression,
};

fn filterCallback(context: ?*anyopaque, payload: []const u8) bool {
    const slot: *FilterSlot = @ptrCast(@alignCast(context.?));
    var data = decodeWithProfile(slot.gpa, slot.dynamic_type, payload, slot.collection_profile) catch return false;
    defer data.deinit();
    const ctx = FilterContext{ .dynamic_type = slot.dynamic_type, .values = data.values };
    return slot.expression.matches(.{ .context = &ctx, .get = filterField });
}

fn refreshFilter(context: ?*anyopaque) void {
    const slot: *FilterSlot = @ptrCast(@alignCast(context.?));
    const compiled = filter_mod.DynamicExpression.initWithParams(
        slot.gpa,
        slot.cft.getFilterExpression(),
        slot.cft.getExpressionParameters(),
    ) catch return;
    var previous = slot.expression;
    slot.expression = compiled;
    previous.deinit();
}

pub const Reader = struct {
    const KeyDecodeContext = struct { dynamic_type: *const DynamicType, collection_profile: cdr.CollectionProfile };
    participant: *participant_mod.Participant,
    local: *participant_mod.LocalReader,
    dynamic_type: *const DynamicType,
    keyed: bool = false,
    key_context: ?*KeyDecodeContext = null,
    filter_slot: ?*FilterSlot = null,

    pub fn init(
        participant: *participant_mod.Participant,
        topic_name: []const u8,
        type_name: []const u8,
        dynamic_type: *const DynamicType,
        options: participant_mod.ReaderOptions,
    ) !Reader {
        if (dynamic_type.kind != .struct_type) return error.UnsupportedType;
        const keyed = dynamic_type.hasKeyMembers();
        var type_owned = try buildTypeInfo(participant.gpa, dynamic_type, type_name);
        defer if (type_owned) |*owned| owned.deinit(participant.gpa);
        var opts = options;
        opts.type_info = if (type_owned) |*owned| owned.registration() else null;
        opts.with_key = keyed;
        const local = try participant.createReader(topic_name, type_name, opts);
        const key_context = installKeyContext(participant, local, dynamic_type) catch |err| {
            participant.destroyReader(local);
            return err;
        };
        return .{
            .participant = participant,
            .local = local,
            .dynamic_type = dynamic_type,
            .keyed = keyed,
            .key_context = key_context,
        };
    }

    /// Create a dynamic reader on a ContentFilteredTopic. The description's
    /// expression is evaluated locally against the decoded dynamic value;
    /// changing the expression parameters recompiles it.
    pub fn initOnContentFilteredTopic(
        participant: *participant_mod.Participant,
        cft: *participant_mod.ContentFilteredTopic,
        dynamic_type: *const DynamicType,
        options: participant_mod.ReaderOptions,
    ) !Reader {
        if (dynamic_type.kind != .struct_type) return error.UnsupportedType;
        const keyed = dynamic_type.hasKeyMembers();
        var type_owned = try buildTypeInfo(participant.gpa, dynamic_type, cft.getTypeName());
        defer if (type_owned) |*owned| owned.deinit(participant.gpa);
        var opts = options;
        opts.type_info = if (type_owned) |*owned| owned.registration() else null;
        opts.with_key = keyed;
        const local = try participant.createReaderOnContentFilteredTopic(cft, opts);
        const key_context = installKeyContext(participant, local, dynamic_type) catch |err| {
            participant.destroyReader(local);
            return err;
        };

        const gpa = participant.gpa;
        errdefer if (key_context) |ctx| gpa.destroy(ctx);
        const slot = gpa.create(FilterSlot) catch |err| {
            if (keyed) local.setKeyExtractor(null, null);
            participant.destroyReader(local);
            return err;
        };
        const compiled = filter_mod.DynamicExpression.initWithParams(
            gpa,
            cft.getFilterExpression(),
            cft.getExpressionParameters(),
        ) catch |err| {
            gpa.destroy(slot);
            if (keyed) local.setKeyExtractor(null, null);
            participant.destroyReader(local);
            return err;
        };
        slot.* = .{
            .gpa = gpa,
            .dynamic_type = dynamic_type,
            .cft = cft,
            .collection_profile = local.collection_profile,
            .expression = compiled,
        };
        local.setFilter(slot, filterCallback);
        local.setContentFilterRefresh(slot, refreshFilter);
        return .{
            .participant = participant,
            .local = local,
            .dynamic_type = dynamic_type,
            .keyed = keyed,
            .key_context = key_context,
            .filter_slot = slot,
        };
    }

    pub fn deinit(self: *Reader) void {
        if (self.filter_slot) |slot| {
            self.local.setContentFilterRefresh(null, null);
            self.local.setFilter(null, null);
            slot.expression.deinit();
            self.participant.gpa.destroy(slot);
            self.filter_slot = null;
        }
        if (self.keyed) self.local.setKeyExtractor(null, null);
        if (self.key_context) |ctx| self.participant.gpa.destroy(ctx);
        self.participant.destroyReader(self.local);
    }

    fn installKeyContext(participant: *participant_mod.Participant, local: *participant_mod.LocalReader, dynamic_type: *const DynamicType) !?*KeyDecodeContext {
        if (!dynamic_type.hasKeyMembers()) return null;
        const context = try participant.gpa.create(KeyDecodeContext);
        context.* = .{ .dynamic_type = dynamic_type, .collection_profile = local.collection_profile };
        local.setKeyExtractor(context, extractKey);
        return context;
    }

    fn extractKey(
        context: ?*anyopaque,
        payload: []const u8,
        out: *std.ArrayList(u8),
        gpa: std.mem.Allocator,
    ) bool {
        const ctx: *const KeyDecodeContext = @ptrCast(@alignCast(context.?));
        const dynamic_type = ctx.dynamic_type;
        var data = decodeWithProfile(gpa, dynamic_type, payload, ctx.collection_profile) catch return false;
        defer data.deinit();
        serializeKey(gpa, out, dynamic_type, .{ .struct_value = data.values }) catch return false;
        return true;
    }

    /// DDS `create_readcondition` with explicit state masks.
    pub fn createReadCondition(
        self: *Reader,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
    ) waitset_mod.ReadCondition {
        return waitset_mod.ReadCondition.initWithMasks(self.local, sample_states, view_states, instance_states);
    }

    pub fn take(self: *Reader, gpa: std.mem.Allocator) !?Data {
        const sample = self.local.take(gpa) orelse return null;
        defer gpa.free(sample.payload);
        return try finishSample(gpa, self.dynamic_type, sample, self.local.collection_profile);
    }

    pub fn read(self: *Reader, gpa: std.mem.Allocator) !?Data {
        const sample = self.local.read(gpa) orelse return null;
        defer gpa.free(sample.payload);
        return try finishSample(gpa, self.dynamic_type, sample, self.local.collection_profile);
    }

    pub fn takeNextInstance(
        self: *Reader,
        gpa: std.mem.Allocator,
        previous: ?[16]u8,
    ) !?Data {
        const sample = self.local.takeNextInstance(gpa, previous) orelse return null;
        defer gpa.free(sample.payload);
        return try finishSample(gpa, self.dynamic_type, sample, self.local.collection_profile);
    }

    pub fn readNextInstance(
        self: *Reader,
        gpa: std.mem.Allocator,
        previous: ?[16]u8,
    ) !?Data {
        const sample = self.local.readNextInstance(gpa, previous) orelse return null;
        defer gpa.free(sample.payload);
        return try finishSample(gpa, self.dynamic_type, sample, self.local.collection_profile);
    }

    pub fn takeInstance(self: *Reader, gpa: std.mem.Allocator, handle: [16]u8) !?Data {
        const sample = self.local.takeInstance(gpa, handle) orelse return null;
        defer gpa.free(sample.payload);
        return try finishSample(gpa, self.dynamic_type, sample, self.local.collection_profile);
    }

    pub fn readInstance(self: *Reader, gpa: std.mem.Allocator, handle: [16]u8) !?Data {
        const sample = self.local.readInstance(gpa, handle) orelse return null;
        defer gpa.free(sample.payload);
        return try finishSample(gpa, self.dynamic_type, sample, self.local.collection_profile);
    }

    /// DDS `take_w_condition` for a dynamic query condition.
    pub fn takeWithCondition(self: *Reader, gpa: std.mem.Allocator, condition: *QueryCondition) !?Data {
        const sample = self.local.takeWithFilter(
            gpa,
            condition.sample_states,
            condition.view_states,
            condition.instance_states,
            condition,
            QueryCondition.predicate,
        ) orelse return null;
        defer gpa.free(sample.payload);
        return try finishSample(gpa, self.dynamic_type, sample, self.local.collection_profile);
    }

    /// DDS `read_w_condition` for a dynamic query condition.
    pub fn readWithCondition(self: *Reader, gpa: std.mem.Allocator, condition: *QueryCondition) !?Data {
        const sample = self.local.readWithFilter(
            gpa,
            condition.sample_states,
            condition.view_states,
            condition.instance_states,
            condition,
            QueryCondition.predicate,
        ) orelse return null;
        defer gpa.free(sample.payload);
        return try finishSample(gpa, self.dynamic_type, sample, self.local.collection_profile);
    }

    /// DDS `wait_for_data` on the underlying reader.
    pub fn waitForData(self: *Reader, timeout_ms: i32) bool {
        return self.local.waitForData(timeout_ms);
    }

    /// DDS `get_key_value`: decode the reader's cached key bytes for an
    /// instance handle. Non-key members carry type defaults.
    pub fn getKeyValue(self: *Reader, handle: [16]u8) !?Data {
        if (!self.keyed) return error.UnsupportedType;
        const gpa = self.participant.gpa;
        self.participant.mutex.lock();
        const cached = self.local.cachedKeyLocked(handle);
        var copy: ?[]u8 = null;
        if (cached) |bytes| copy = gpa.dupe(u8, bytes) catch null;
        self.participant.mutex.unlock();
        const key_bytes = copy orelse return null;
        defer gpa.free(key_bytes);
        var data = try decodeKeyValue(gpa, self.dynamic_type, key_bytes);
        data.instance_handle = handle;
        data.instance_state = self.local.instanceState(handle) orelse .alive;
        data.info.instance_handle = handle;
        data.info.instance_state = data.instance_state;
        return data;
    }

    /// Decode a data sample, or return an empty value for a dispose/unregister
    /// control sample whose payload is key-only.
    fn finishSample(
        gpa: std.mem.Allocator,
        dynamic_type: *const DynamicType,
        sample: participant_mod.ReceivedSample,
        profile: cdr.CollectionProfile,
    ) !Data {
        var data = if (sample.valid)
            try decodeWithProfile(gpa, dynamic_type, sample.payload, profile)
        else
            Data{
                .arena = std.heap.ArenaAllocator.init(gpa),
                .type = dynamic_type,
                .values = &.{},
            };
        data.instance_handle = sample.key_hash orelse [_]u8{0} ** 16;
        data.instance_state = sample.instance_state;
        data.info = sample.info();
        return data;
    }

    /// DDS `lookup_instance`: compute the instance handle for a key value.
    pub fn lookupInstance(self: *Reader, value: Value) ![16]u8 {
        if (!self.keyed) return error.UnsupportedType;
        return keyHash(self.participant.gpa, self.dynamic_type, value);
    }

    /// DDS `get_matched_publications`: GUIDs of matched remote writers.
    pub fn matchedPublicationGuids(self: *Reader, gpa: std.mem.Allocator) ![]types.Guid {
        return self.local.matchedPublicationGuids(gpa);
    }

    /// Discovered data for every matched remote writer. Release with
    /// `Participant.freeEndpointSnapshot`.
    pub fn matchedPublications(self: *Reader, gpa: std.mem.Allocator) ![]participant_mod.RemoteEndpointInfo {
        return self.participant.matchedPublicationInfos(self.local, gpa);
    }

    /// DDS `get_matched_publication_data`.
    pub fn getMatchedPublicationData(
        self: *Reader,
        gpa: std.mem.Allocator,
        guid: types.Guid,
    ) !?participant_mod.RemoteEndpointInfo {
        return self.participant.matchedPublicationInfo(self.local, gpa, guid);
    }

    pub fn getSubscriptionMatchedStatus(self: *Reader) status_mod.MatchedStatus {
        return self.local.getSubscriptionMatchedStatus();
    }

    pub fn getRequestedDeadlineMissedStatus(self: *Reader) status_mod.DeadlineMissedStatus {
        return self.local.getRequestedDeadlineMissedStatus();
    }

    pub fn getRequestedIncompatibleQosStatus(self: *Reader) status_mod.IncompatibleQosStatus {
        return self.local.getRequestedIncompatibleQosStatus();
    }

    pub fn getLivelinessChangedStatus(self: *Reader) status_mod.LivelinessChangedStatus {
        return self.local.getLivelinessChangedStatus();
    }

    pub fn getSampleRejectedStatus(self: *Reader) status_mod.SampleRejectedStatus {
        return self.local.getSampleRejectedStatus();
    }

    pub fn getSampleLostStatus(self: *Reader) status_mod.CountStatus {
        return self.local.getSampleLostStatus();
    }

    pub fn getDataReaderCacheStatus(self: *Reader) status_mod.DataReaderCacheStatus {
        return self.local.getDataReaderCacheStatus();
    }

    /// Block until every matched durable writer replayed its history.
    pub fn waitForHistoricalData(self: *Reader, timeout_ms: i32) bool {
        return self.local.waitForHistoricalData(timeout_ms);
    }

    pub fn instanceHandle(self: *Reader) [16]u8 {
        return self.local.instanceHandle();
    }

    pub fn enable(self: *Reader) !void {
        return self.local.enable();
    }
};

/// DDS QueryCondition for a dynamic reader: a SQL-like expression evaluated
/// against queued samples at read/take time.
pub const QueryCondition = struct {
    gpa: std.mem.Allocator,
    reader: *Reader,
    expression: filter_mod.DynamicExpression,
    sample_states: u8 = waitset_mod.SampleStateMask.any,
    view_states: u8 = waitset_mod.ViewStateMask.any,
    instance_states: u8 = waitset_mod.InstanceStateMask.any,

    pub fn init(reader: *Reader, gpa: std.mem.Allocator, expression: []const u8) !QueryCondition {
        return .{
            .gpa = gpa,
            .reader = reader,
            .expression = try filter_mod.DynamicExpression.init(gpa, expression),
        };
    }

    /// Like `init`, with `%0`..`%9` replaced by `params`.
    pub fn initWithParams(
        reader: *Reader,
        gpa: std.mem.Allocator,
        expression: []const u8,
        params: []const []const u8,
    ) !QueryCondition {
        return .{
            .gpa = gpa,
            .reader = reader,
            .expression = try filter_mod.DynamicExpression.initWithParams(gpa, expression, params),
        };
    }

    pub fn deinit(self: *QueryCondition) void {
        self.expression.deinit();
    }

    /// DDS `get_query_expression`.
    pub fn getQueryExpression(self: *const QueryCondition) []const u8 {
        return self.expression.sourceText();
    }

    /// DDS `get_query_parameters`.
    pub fn getQueryParameters(self: *const QueryCondition) []const []const u8 {
        return self.expression.parameters();
    }

    /// DDS `set_query_parameters`: replace `%0`..`%9` and rebuild the
    /// compiled predicate. On error the previous expression is kept.
    pub fn setQueryParameters(self: *QueryCondition, params: []const []const u8) !void {
        const replacement = try filter_mod.DynamicExpression.initWithParams(self.gpa, self.expression.sourceText(), params);
        self.expression.deinit();
        self.expression = replacement;
    }

    pub fn setStateMasks(self: *QueryCondition, sample: u8, view: u8, instance: u8) void {
        self.sample_states = sample;
        self.view_states = view;
        self.instance_states = instance;
    }

    /// DDS `get_sample_state_mask`.
    pub fn getSampleStateMask(self: *const QueryCondition) u8 {
        return self.sample_states;
    }

    /// DDS `get_view_state_mask`.
    pub fn getViewStateMask(self: *const QueryCondition) u8 {
        return self.view_states;
    }

    /// DDS `get_instance_state_mask`.
    pub fn getInstanceStateMask(self: *const QueryCondition) u8 {
        return self.instance_states;
    }

    fn matches(self: *QueryCondition, payload: []const u8) bool {
        var data = decodeWithProfile(self.gpa, self.reader.dynamic_type, payload, self.reader.local.collection_profile) catch return false;
        defer data.deinit();
        const ctx = FilterContext{ .dynamic_type = self.reader.dynamic_type, .values = data.values };
        return self.expression.matches(.{ .context = &ctx, .get = filterField });
    }

    fn predicate(context: ?*anyopaque, payload: []const u8) bool {
        const self: *QueryCondition = @ptrCast(@alignCast(context.?));
        return self.matches(payload);
    }
};

const testing = std.testing;

const TestNested = struct {
    id: u32,
    label: []const u8,
};

const TestSample = struct {
    flag: bool,
    small: i8,
    count: u32,
    total: u64,
    ratio: f64,
    nested: TestNested,
};

fn buildTestType(builder: *TypeBuilder) !*const DynamicType {
    const nested = try builder.structType("TestNested", &.{
        .{ .name = "id", .type = &uint32_type },
        .{ .name = "label", .type = &string_type },
    });
    return builder.structType("TestSample", &.{
        .{ .name = "flag", .type = &boolean_type },
        .{ .name = "small", .type = &int8_type },
        .{ .name = "count", .type = &uint32_type },
        .{ .name = "total", .type = &uint64_type },
        .{ .name = "ratio", .type = &float64_type },
        .{ .name = "nested", .type = nested },
    });
}

fn testValue() Value {
    const nested = [_]Value{
        .{ .uint = 7 },
        .{ .string = "hello" },
    };
    const values = [_]Value{
        .{ .boolean = true },
        .{ .int = -3 },
        .{ .uint = 42 },
        .{ .uint = 1 << 40 },
        .{ .float = 0.25 },
        .{ .struct_value = &nested },
    };
    return .{ .struct_value = &values };
}

fn expectTestValue(value: Value) !void {
    const values = switch (value) {
        .struct_value => |items| items,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(usize, 6), values.len);
    try testing.expect(values[0].boolean);
    try testing.expectEqual(@as(i64, -3), values[1].int);
    try testing.expectEqual(@as(u64, 42), values[2].uint);
    try testing.expectEqual(@as(u64, 1 << 40), values[3].uint);
    try testing.expectEqual(@as(f64, 0.25), values[4].float);
    const nested = switch (values[5]) {
        .struct_value => |items| items,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u64, 7), nested[0].uint);
    try testing.expectEqualStrings("hello", nested[1].string);
}

test "dynamic data round-trip in both endiannesses" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const dynamic_type = try buildTestType(&builder);

    inline for (.{ cdr.RepresentationIdentifier.cdr_le, cdr.RepresentationIdentifier.cdr_be, cdr.RepresentationIdentifier.cdr2_le }) |representation| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try encode(allocator, &buf, dynamic_type, testValue(), representation);
        var data = try decode(allocator, dynamic_type, buf.items);
        defer data.deinit();
        try expectTestValue(.{ .struct_value = data.values });
        try testing.expectEqualStrings("hello", data.field("nested").?.struct_value[1].string);
    }
}

test "dynamic data rejects mismatched value kinds" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const dynamic_type = try buildTestType(&builder);
    const values = [_]Value{
        .{ .boolean = true },
        .{ .int = -3 },
        .{ .uint = 42 },
        .{ .uint = 1 },
        .{ .float = 0.5 },
        .{ .string = "not a struct" },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try testing.expectError(
        error.TypeMismatch,
        encode(allocator, &buf, dynamic_type, .{ .struct_value = @constCast(&values) }, .cdr_le),
    );
}

test "dynamic sequences and arrays match the comptime CDR layout" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const seq_type = try builder.sequenceType(&uint32_type, 0);
    const arr_type = try builder.arrayType(&uint16_type, 3);
    const dyn_type = try builder.structType("SeqSample", &.{
        .{ .name = "values", .type = seq_type },
        .{ .name = "fixed", .type = arr_type },
    });

    const seq_values = [_]Value{ .{ .uint = 1 }, .{ .uint = 2 }, .{ .uint = 3 } };
    const arr_values = [_]Value{ .{ .uint = 4 }, .{ .uint = 5 }, .{ .uint = 6 } };
    const values = [_]Value{
        .{ .sequence = &seq_values },
        .{ .array_value = &arr_values },
    };
    var dynamic_buf: std.ArrayList(u8) = .empty;
    defer dynamic_buf.deinit(allocator);
    try encode(allocator, &dynamic_buf, dyn_type, .{ .struct_value = &values }, .cdr_le);

    const Oracle = struct { values: []const u32, fixed: [3]u16 };
    var oracle_buf: std.ArrayList(u8) = .empty;
    defer oracle_buf.deinit(allocator);
    var oracle_enc = try cdr.beginEncapsulated(allocator, &oracle_buf, .cdr_le);
    try oracle_enc.write(Oracle{ .values = &.{ 1, 2, 3 }, .fixed = .{ 4, 5, 6 } });
    try testing.expectEqualSlices(u8, oracle_buf.items, dynamic_buf.items);

    var data = try decode(allocator, dyn_type, dynamic_buf.items);
    defer data.deinit();
    const decoded_seq = data.field("values").?.sequence;
    try testing.expectEqual(@as(usize, 3), decoded_seq.len);
    try testing.expectEqual(@as(u64, 2), decoded_seq[1].uint);
    const decoded_arr = data.field("fixed").?.array_value;
    try testing.expectEqual(@as(usize, 3), decoded_arr.len);
    try testing.expectEqual(@as(u64, 6), decoded_arr[2].uint);
}

test "dynamic sequence bounds are enforced" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const seq_type = try builder.sequenceType(&uint32_type, 2);
    const dyn_type = try builder.structType("BoundedSeq", &.{
        .{ .name = "values", .type = seq_type },
    });
    const seq_values = [_]Value{ .{ .uint = 1 }, .{ .uint = 2 }, .{ .uint = 3 } };
    const values = [_]Value{.{ .sequence = &seq_values }};
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try testing.expectError(
        error.ValueOutOfRange,
        encode(allocator, &buf, dyn_type, .{ .struct_value = &values }, .cdr_le),
    );
}

test "dynamic collection sequences match independent CycloneDDS CDR1 and XCDR2" {
    var builder = TypeBuilder.init(testing.allocator);
    defer builder.deinit();
    const cell = try builder.structType("collections::Cell", &.{ .{ .name = "value", .type = &int32_type }, .{ .name = "label", .type = &string_type } });
    const color = try builder.enumType("collections::Color", &.{ .{ .name = "RED", .value = 0 }, .{ .name = "GREEN", .value = 1 }, .{ .name = "BLUE", .value = 2 } });
    const intseq = try builder.sequenceType(&int32_type, 0);
    const pair = try builder.arrayType(&uint32_type, 2);
    const dynamic_type = try builder.structType("collections::Sequences", &.{
        .{ .name = "ints", .type = intseq },
        .{ .name = "wide", .type = try builder.sequenceType(&uint64_type, 0) },
        .{ .name = "text", .type = try builder.sequenceType(&string_type, 0) },
        .{ .name = "cells", .type = try builder.sequenceType(cell, 0) },
        .{ .name = "colors", .type = try builder.sequenceType(color, 0) },
        .{ .name = "nested", .type = try builder.sequenceType(intseq, 0) },
        .{ .name = "pairs", .type = try builder.sequenceType(pair, 0) },
        .{ .name = "tail", .type = &uint32_type },
    });
    const intvalues = [_]Value{ .{ .int = 1 }, .{ .int = -2 }, .{ .int = 3 } };
    const fields = [_]Value{
        .{ .sequence = &intvalues },
        .{ .sequence = &.{ .{ .uint = 0x1122334455667788 }, .{ .uint = 0x9988776655443322 } } },
        .{ .sequence = &.{ .{ .string = "one" }, .{ .string = "xy" } } },
        .{ .sequence = &.{ .{ .struct_value = &.{ .{ .int = 7 }, .{ .string = "cell" } } }, .{ .struct_value = &.{ .{ .int = 9 }, .{ .string = "x" } } } } },
        .{ .sequence = &.{ .{ .enum_value = 0 }, .{ .enum_value = 2 } } },
        .{ .sequence = &.{ .{ .sequence = &intvalues }, .{ .sequence = &.{} } } },
        .{ .sequence = &.{ .{ .array_value = &.{ .{ .uint = 10 }, .{ .uint = 11 } } }, .{ .array_value = &.{ .{ .uint = 12 }, .{ .uint = 13 } } } } },
        .{ .uint = 99 },
    };
    inline for (.{ cdr.RepresentationIdentifier.cdr_le, cdr.RepresentationIdentifier.cdr_be, cdr.RepresentationIdentifier.cdr2_le, cdr.RepresentationIdentifier.cdr2_be }) |rep| {
        const expected = @embedFile(if (rep == .cdr_le) "../cdr/testdata/collections/cyclone_sequences.v1.le.bin" else if (rep == .cdr_be) "../cdr/testdata/collections/cyclone_sequences.v1.be.bin" else if (rep == .cdr2_le) "../cdr/testdata/collections/cyclone_sequences.v2.le.bin" else "../cdr/testdata/collections/cyclone_sequences.v2.be.bin");
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(testing.allocator);
        try encode(testing.allocator, &buffer, dynamic_type, .{ .struct_value = &fields }, rep);
        try testing.expectEqualSlices(u8, expected, buffer.items[4..]);
        var value = try decode(testing.allocator, dynamic_type, buffer.items);
        defer value.deinit();
        try testing.expectEqual(@as(u64, 0x1122334455667788), value.field("wide").?.sequence[0].uint);
        try testing.expectEqual(@as(i64, 2), value.field("colors").?.sequence[1].enum_value);
        try testing.expectEqual(@as(usize, 0), value.field("nested").?.sequence[1].sequence.len);
        try testing.expectEqualStrings("xy", value.field("text").?.sequence[1].string);
    }
}

test "dynamic collection map follows the independent Entry-sequence oracle" {
    var builder = TypeBuilder.init(testing.allocator);
    defer builder.deinit();
    const map = try builder.mapType(&string_type, &uint32_type, 0);
    const dynamic_type = try builder.structType("Map", &.{.{ .name = "entries", .type = map }});
    const fields = [_]Value{.{ .map_value = &.{ .{ .key = .{ .string = "alpha" }, .value = .{ .uint = 1 } }, .{ .key = .{ .string = "beta" }, .value = .{ .uint = 2 } } } }};
    inline for (.{ cdr.RepresentationIdentifier.cdr_le, cdr.RepresentationIdentifier.cdr_be, cdr.RepresentationIdentifier.cdr2_le, cdr.RepresentationIdentifier.cdr2_be }) |rep| {
        const expected = @embedFile(if (rep == .cdr_le) "../cdr/testdata/collections/cyclone_map_string_primitive.v1.le.bin" else if (rep == .cdr_be) "../cdr/testdata/collections/cyclone_map_string_primitive.v1.be.bin" else if (rep == .cdr2_le) "../cdr/testdata/collections/cyclone_map_string_primitive.v2.le.bin" else "../cdr/testdata/collections/cyclone_map_string_primitive.v2.be.bin");
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(testing.allocator);
        try encode(testing.allocator, &buffer, dynamic_type, .{ .struct_value = &fields }, rep);
        try testing.expectEqualSlices(u8, expected, buffer.items[4..]);
        var decoded = try decode(testing.allocator, dynamic_type, buffer.items);
        defer decoded.deinit();
        try testing.expectEqualStrings("alpha", decoded.field("entries").?.map_value[0].key.string);
        try testing.expectEqual(@as(u64, 2), decoded.field("entries").?.map_value[1].value.uint);
    }
}

test "dynamic Fast-CDR collection profile matches independent vendor bytes" {
    var builder = TypeBuilder.init(testing.allocator);
    defer builder.deinit();
    const color = try builder.enumType("ProfileColor", &.{ .{ .name = "RED", .value = 0 }, .{ .name = "GREEN", .value = 1 }, .{ .name = "BLUE", .value = 2 } });
    const dynamic_type = try builder.structType("ProfileSample", &.{
        .{ .name = "id", .type = &uint32_type },
        .{ .name = "colors", .type = try builder.sequenceType(color, 0) },
        .{ .name = "attrs", .type = try builder.mapType(&string_type, &uint32_type, 0) },
        .{ .name = "tail", .type = &uint32_type },
    });
    const fields = [_]Value{
        .{ .uint = 42 },                                                                                                                                 .{ .sequence = &.{ .{ .enum_value = 0 }, .{ .enum_value = 2 } } },
        .{ .map_value = &.{ .{ .key = .{ .string = "alpha" }, .value = .{ .uint = 1 } }, .{ .key = .{ .string = "beta" }, .value = .{ .uint = 2 } } } }, .{ .uint = 99 },
    };
    inline for (.{ cdr.RepresentationIdentifier.cdr2_le, cdr.RepresentationIdentifier.cdr2_be }) |rep| {
        const expected = @embedFile(if (rep == .cdr2_le) "../cdr/testdata/fastcdr_profile/profile.v2.le.bin" else "../cdr/testdata/fastcdr_profile/profile.v2.be.bin");
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(testing.allocator);
        try encodeWithProfile(testing.allocator, &bytes, dynamic_type, .{ .struct_value = &fields }, rep, .fast_cdr_2);
        try testing.expectEqualSlices(u8, expected, bytes.items[4..]);
        var decoded = try decodeWithProfile(testing.allocator, dynamic_type, bytes.items, .fast_cdr_2);
        defer decoded.deinit();
        try testing.expectEqual(@as(i64, 2), decoded.field("colors").?.sequence[1].enum_value);
        try testing.expectEqualStrings("alpha", decoded.field("attrs").?.map_value[0].key.string);
        try testing.expectError(error.EndOfBuffer, decode(testing.allocator, dynamic_type, bytes.items));
    }
}

test "dynamic non-primitive multidimensional arrays match XCDR1 and XCDR2" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const inner = try builder.structType("Cell", &.{.{ .name = "value", .type = &uint32_type }});
    const row = try builder.arrayType(inner, 2);
    const matrix = try builder.arrayType(row, 2);
    const dynamic_type = try builder.structType("Matrix", &.{.{ .name = "grid", .type = matrix }});
    const cell = [_]Value{.{ .uint = 42 }};
    const cells = [_]Value{ .{ .struct_value = &cell }, .{ .struct_value = &cell } };
    const rows = [_]Value{ .{ .array_value = &cells }, .{ .array_value = &cells } };
    const fields = [_]Value{.{ .array_value = &rows }};
    const Cell = struct { value: u32 };
    const Matrix = struct { grid: [2][2]Cell };
    const expected = Matrix{ .grid = .{ .{ .{ .value = 42 }, .{ .value = 42 } }, .{ .{ .value = 42 }, .{ .value = 42 } } } };
    inline for (.{ cdr.RepresentationIdentifier.cdr_le, .cdr_be, .cdr2_le, .cdr2_be }) |rep| {
        var dynamic_buf: std.ArrayList(u8) = .empty;
        defer dynamic_buf.deinit(allocator);
        try encode(allocator, &dynamic_buf, dynamic_type, .{ .struct_value = &fields }, rep);
        var oracle: std.ArrayList(u8) = .empty;
        defer oracle.deinit(allocator);
        var enc = try cdr.beginEncapsulated(allocator, &oracle, rep);
        try enc.write(expected);
        try testing.expectEqualSlices(u8, oracle.items, dynamic_buf.items);
        var decoded = try decode(allocator, dynamic_type, dynamic_buf.items);
        defer decoded.deinit();
        const result = decoded.field("grid").?.array_value;
        try testing.expectEqual(@as(u64, 42), result[1].array_value[1].struct_value[0].uint);
        if (rep == .cdr2_le or rep == .cdr2_be) {
            // The whole 2-D array has a single delimiter for four cells.
            try testing.expectEqual(@as(usize, 24), dynamic_buf.items.len);
        }
    }
}

test "dynamic enums match the comptime CDR layout" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const color = try builder.enumType("Color", &.{
        .{ .name = "RED", .value = 0 },
        .{ .name = "GREEN", .value = 1 },
        .{ .name = "BLUE", .value = 2 },
    });
    const dyn_type = try builder.structType("EnumSample", &.{
        .{ .name = "color", .type = color },
        .{ .name = "id", .type = &uint32_type },
    });
    const values = [_]Value{
        .{ .enum_value = 2 },
        .{ .uint = 9 },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try encode(allocator, &buf, dyn_type, .{ .struct_value = &values }, .cdr_le);

    const Oracle = struct { color: enum(u32) { RED, GREEN, BLUE }, id: u32 };
    var oracle_buf: std.ArrayList(u8) = .empty;
    defer oracle_buf.deinit(allocator);
    var oracle_enc = try cdr.beginEncapsulated(allocator, &oracle_buf, .cdr_le);
    try oracle_enc.write(Oracle{ .color = .BLUE, .id = 9 });
    try testing.expectEqualSlices(u8, oracle_buf.items, buf.items);

    var data = try decode(allocator, dyn_type, buf.items);
    defer data.deinit();
    try testing.expectEqual(@as(i64, 2), data.field("color").?.enum_value);
    try testing.expectEqual(@as(i64, 1), color.enumLiteralValue("GREEN").?);
}

test "dynamic unions match the comptime CDR layout" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const selector = try builder.enumType("Selector", &.{
        .{ .name = "NUM", .value = 0 },
        .{ .name = "TEXT", .value = 1 },
    });
    const variant_type = try builder.unionType("Variant", selector, &.{
        .{ .labels = &.{0}, .member = .{ .name = "num", .type = &uint32_type } },
        .{ .labels = &.{1}, .member = .{ .name = "text", .type = &string_type } },
    }, null);
    const dyn_type = try builder.structType("UnionSample", &.{
        .{ .name = "variant", .type = variant_type },
    });

    const num_value = Value{ .uint = 42 };
    const values = [_]Value{
        .{ .union_value = .{ .discriminator = 0, .value = &num_value } },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try encode(allocator, &buf, dyn_type, .{ .struct_value = &values }, .cdr_le);

    const Selector = enum(u32) { NUM, TEXT };
    const Oracle = union(Selector) { NUM: u32, TEXT: []const u8 };
    var oracle_buf: std.ArrayList(u8) = .empty;
    defer oracle_buf.deinit(allocator);
    var oracle_enc = try cdr.beginEncapsulated(allocator, &oracle_buf, .cdr_le);
    try oracle_enc.write(Oracle{ .NUM = 42 });
    try testing.expectEqualSlices(u8, oracle_buf.items, buf.items);

    var data = try decode(allocator, dyn_type, buf.items);
    defer data.deinit();
    const variant = data.field("variant").?.union_value;
    try testing.expectEqual(@as(i64, 0), variant.discriminator);
    try testing.expectEqual(@as(u64, 42), variant.value.uint);

    const text_value = Value{ .string = "hello" };
    const text_values = [_]Value{
        .{ .union_value = .{ .discriminator = 1, .value = &text_value } },
    };
    try encode(allocator, &buf, dyn_type, .{ .struct_value = &text_values }, .cdr_le);
    var text_data = try decode(allocator, dyn_type, buf.items);
    defer text_data.deinit();
    const text_variant = text_data.field("variant").?.union_value;
    try testing.expectEqual(@as(i64, 1), text_variant.discriminator);
    try testing.expectEqualStrings("hello", text_variant.value.string);
}

test "dynamic union default member handles unknown discriminators" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const variant_type = try builder.unionType("DefaultVariant", &uint32_type, &.{
        .{ .labels = &.{0}, .member = .{ .name = "num", .type = &uint32_type } },
    }, .{ .name = "fallback", .type = &uint32_type });
    const dyn_type = try builder.structType("DefaultUnionSample", &.{
        .{ .name = "variant", .type = variant_type },
    });
    const fallback_value = Value{ .uint = 7 };
    const values = [_]Value{
        .{ .union_value = .{ .discriminator = 5, .value = &fallback_value } },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try encode(allocator, &buf, dyn_type, .{ .struct_value = &values }, .cdr_le);
    var data = try decode(allocator, dyn_type, buf.items);
    defer data.deinit();
    const variant = data.field("variant").?.union_value;
    try testing.expectEqual(@as(i64, 5), variant.discriminator);
    try testing.expectEqual(@as(u64, 7), variant.value.uint);
}

test "dynamic optional members match XCDR2 presence encoding" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("OptionalSample", &.{
        .{ .name = "id", .type = &uint32_type },
        .{ .name = "maybe", .type = &uint32_type, .optional = true },
    });

    const Oracle = struct { id: u32, maybe: ?u32 };
    inline for (.{ @as(?u32, null), @as(?u32, 7) }) |maybe| {
        const values = [_]Value{
            .{ .uint = 5 },
            if (maybe) |number| .{ .uint = number } else .none,
        };
        var dynamic_buf: std.ArrayList(u8) = .empty;
        defer dynamic_buf.deinit(allocator);
        try encode(allocator, &dynamic_buf, dyn_type, .{ .struct_value = &values }, .cdr2_le);

        var oracle_buf: std.ArrayList(u8) = .empty;
        defer oracle_buf.deinit(allocator);
        var oracle_enc = try cdr.beginEncapsulated(allocator, &oracle_buf, .cdr2_le);
        try oracle_enc.write(Oracle{ .id = 5, .maybe = maybe });
        try testing.expectEqualSlices(u8, oracle_buf.items, dynamic_buf.items);

        var data = try decode(allocator, dyn_type, dynamic_buf.items);
        defer data.deinit();
        if (maybe) |number| {
            try testing.expectEqual(@as(u64, number), data.field("maybe").?.uint);
        } else {
            try testing.expect(isNone(data.field("maybe").?));
        }
    }
}

test "dynamic maps match the comptime CDR layout" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const map_type = try builder.mapType(&string_type, &uint32_type, 0);
    const dyn_type = try builder.structType("MapSample", &.{
        .{ .name = "attrs", .type = map_type },
    });
    const entries = [_]MapEntry{
        .{ .key = .{ .string = "alpha" }, .value = .{ .uint = 1 } },
        .{ .key = .{ .string = "beta" }, .value = .{ .uint = 2 } },
    };
    const values = [_]Value{.{ .map_value = &entries }};
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try encode(allocator, &buf, dyn_type, .{ .struct_value = &values }, .cdr_le);

    const AttrMap = xtypes_mod.Map(cdr.Str, u32, 0);
    var oracle_entries = [_]AttrMap.Entry{
        .{ .key = .{ .value = "alpha" }, .value = 1 },
        .{ .key = .{ .value = "beta" }, .value = 2 },
    };
    const Oracle = struct { attrs: AttrMap };
    var oracle_buf: std.ArrayList(u8) = .empty;
    defer oracle_buf.deinit(allocator);
    var oracle_enc = try cdr.beginEncapsulated(allocator, &oracle_buf, .cdr_le);
    try oracle_enc.write(Oracle{ .attrs = .{ .entries = &oracle_entries } });
    try testing.expectEqualSlices(u8, oracle_buf.items, buf.items);

    var data = try decode(allocator, dyn_type, buf.items);
    defer data.deinit();
    const decoded = data.field("attrs").?.map_value;
    try testing.expectEqual(@as(usize, 2), decoded.len);
    try testing.expectEqualStrings("beta", decoded[1].key.string);
    try testing.expectEqual(@as(u64, 2), decoded[1].value.uint);
}

test "dynamic keys match the comptime key serialization and hash" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("KeySample", &.{
        .{ .name = "id", .type = &uint32_type, .key = true },
        .{ .name = "name", .type = &string_type, .key = true },
        .{ .name = "value", .type = &uint32_type },
    });

    const Oracle = struct { id: u32, name: cdr.Str, value: u32 };
    const oracle_value = Oracle{ .id = 7, .name = .{ .value = "alpha" }, .value = 99 };
    var oracle_buf: std.ArrayList(u8) = .empty;
    defer oracle_buf.deinit(allocator);
    try key_mod.serializeKey(Oracle, &.{ "id", "name" }, oracle_value, allocator, &oracle_buf);

    const values = [_]Value{
        .{ .uint = 7 },
        .{ .string = "alpha" },
        .{ .uint = 99 },
    };
    const value = Value{ .struct_value = &values };
    var dynamic_buf: std.ArrayList(u8) = .empty;
    defer dynamic_buf.deinit(allocator);
    try serializeKey(allocator, &dynamic_buf, dyn_type, value);
    try testing.expectEqualSlices(u8, oracle_buf.items, dynamic_buf.items);

    const oracle_hash = try key_mod.hash(Oracle, &.{ "id", "name" }, oracle_value, allocator);
    const dynamic_hash = try keyHash(allocator, dyn_type, value);
    try testing.expectEqualSlices(u8, &oracle_hash, &dynamic_hash);
}

test "runtime dynamic TypeInformation matches the comptime builder" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("DynTypeInfo", &.{
        .{ .name = "seq", .type = &uint32_type },
        .{ .name = "key", .type = &uint32_type, .key = true },
        .{ .name = "label", .type = &string_type },
        .{ .name = "maybe", .type = &uint32_type, .optional = true },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    const root = try collectType(&ctx, allocator, dyn_type);
    ctx.types.items[root].struct_type.name = "DynTypeInfo";
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);

    const ComptimeSample = struct { seq: u32, key: u32, label: cdr.Str, maybe: ?u32 };
    const minimal = xtypes_mod.minimalTypeObject(ComptimeSample, &.{"key"}).?;
    const complete = xtypes_mod.completeTypeObject(ComptimeSample, &.{"key"}, "DynTypeInfo").?;
    try testing.expectEqualSlices(u8, minimal.slice(), owned.objects[0]);
    try testing.expectEqualSlices(u8, complete.slice(), owned.objects[1]);
    const info = xtypes_mod.typeInformationFrom(minimal.slice(), complete.slice());
    try testing.expectEqualSlices(u8, info.slice(), owned.information);
}

test "runtime nested TypeInformation matches the comptime builder" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const inner = try builder.structType("DynInner", &.{
        .{ .name = "id", .type = &uint32_type },
        .{ .name = "label", .type = &string_type },
    });
    const outer = try builder.structType("DynOuter", &.{
        .{ .name = "inner", .type = inner },
        .{ .name = "value", .type = &uint32_type },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    const root = try collectType(&ctx, allocator, outer);
    ctx.types.items[root].struct_type.name = "DynOuter";
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);

    const ComptimeInner = struct { id: u32, label: cdr.Str };
    const ComptimeOuter = struct { inner: ComptimeInner, value: u32 };
    const set = xtypes_mod.buildTypeSet(ComptimeOuter, &.{}, "DynOuter").?;
    // Minimal objects and hashes do not embed type names, so they must match
    // byte-for-byte; dependency order is inner first, root last.
    try testing.expectEqualSlices(u8, set.minimal[0].slice(), owned.objects[0]);
    try testing.expectEqualSlices(u8, set.minimal[1].slice(), owned.objects[2]);
    try testing.expectEqualSlices(u8, &set.hashes[0], &owned.hashes[0]);
    try testing.expectEqualSlices(u8, &set.hashes[1], &owned.hashes[2]);
}

test "runtime enum TypeInformation matches the comptime builder" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const color = try builder.enumType("DynColorTI", &.{
        .{ .name = "RED", .value = 0 },
        .{ .name = "GREEN", .value = 1 },
        .{ .name = "BLUE", .value = 2 },
    });
    const sample = try builder.structType("DynEnumTI", &.{
        .{ .name = "color", .type = color },
        .{ .name = "value", .type = &uint32_type },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    const root = try collectType(&ctx, allocator, sample);
    ctx.types.items[root].struct_type.name = "DynEnumTI";
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);

    const ComptimeColor = enum(u32) { RED, GREEN, BLUE };
    const ComptimeSample = struct { color: ComptimeColor, value: u32 };
    const set = xtypes_mod.buildTypeSet(ComptimeSample, &.{}, "DynEnumTI").?;
    try testing.expectEqualSlices(u8, set.minimal[0].slice(), owned.objects[0]);
    try testing.expectEqualSlices(u8, set.minimal[1].slice(), owned.objects[2]);
    try testing.expectEqualSlices(u8, &set.hashes[0], &owned.hashes[0]);
    try testing.expectEqualSlices(u8, &set.hashes[1], &owned.hashes[2]);
}

test "runtime collection TypeInformation matches the comptime builder" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const seq = try builder.sequenceType(&uint32_type, 0);
    const arr = try builder.arrayType(&uint16_type, 3);
    const map = try builder.mapType(&string_type, &uint32_type, 0);
    const sample = try builder.structType("DynCollections", &.{
        .{ .name = "values", .type = seq },
        .{ .name = "fixed", .type = arr },
        .{ .name = "attrs", .type = map },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    const root = try collectType(&ctx, allocator, sample);
    ctx.types.items[root].struct_type.name = "DynCollections";
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);

    const ComptimeSample = struct {
        values: []const u32,
        fixed: [3]u16,
        attrs: xtypes_mod.Map(cdr.Str, u32, 0),
    };
    const set = xtypes_mod.buildTypeSet(ComptimeSample, &.{}, "DynCollections").?;
    try testing.expectEqualSlices(u8, set.minimal[0].slice(), owned.objects[0]);
    try testing.expectEqualSlices(u8, set.complete[0].slice(), owned.objects[1]);
    const info = xtypes_mod.typeInformationFrom(set.minimal[0].slice(), set.complete[0].slice());
    try testing.expectEqualSlices(u8, info.slice(), owned.information);
}

test "runtime union TypeInformation matches the comptime builder" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const selector = try builder.enumType("DynUnionSelector", &.{
        .{ .name = "NUM", .value = 0 },
        .{ .name = "TEXT", .value = 1 },
    });
    const variant = try builder.unionType("DynUnionTI", selector, &.{
        .{ .labels = &.{0}, .member = .{ .name = "NUM", .type = &uint32_type } },
        .{ .labels = &.{1}, .member = .{ .name = "TEXT", .type = &string_type } },
    }, null);
    const sample = try builder.structType("DynUnionSample", &.{
        .{ .name = "variant", .type = variant },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    const root = try collectType(&ctx, allocator, sample);
    ctx.types.items[root].struct_type.name = "DynUnionSample";
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);

    const ComptimeSelector = enum(u32) { NUM, TEXT };
    const ComptimeVariant = union(ComptimeSelector) { NUM: u32, TEXT: cdr.Str };
    const ComptimeSample = struct { variant: ComptimeVariant };
    const set = xtypes_mod.buildTypeSet(ComptimeSample, &.{}, "DynUnionSample").?;
    try testing.expectEqualSlices(u8, set.minimal[0].slice(), owned.objects[0]);
    try testing.expectEqualSlices(u8, set.minimal[1].slice(), owned.objects[2]);
    try testing.expectEqualSlices(u8, set.minimal[2].slice(), owned.objects[4]);
    try testing.expectEqualSlices(u8, &set.hashes[0], &owned.hashes[0]);
    try testing.expectEqualSlices(u8, &set.hashes[1], &owned.hashes[2]);
    try testing.expectEqualSlices(u8, &set.hashes[2], &owned.hashes[4]);
}

test "runtime wide character TypeInformation matches the comptime builder" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const sample = try builder.structType("DynWideTI", &.{
        .{ .name = "code", .type = &wchar_type },
        .{ .name = "text", .type = &wstring_type },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    const root = try collectType(&ctx, allocator, sample);
    ctx.types.items[root].struct_type.name = "DynWideTI";
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);

    const ComptimeSample = struct { code: cdr.WChar, text: cdr.WStr };
    const set = xtypes_mod.buildTypeSet(ComptimeSample, &.{}, "DynWideTI").?;
    try testing.expectEqualSlices(u8, set.minimal[0].slice(), owned.objects[0]);
    try testing.expectEqualSlices(u8, &set.hashes[0], &owned.hashes[0]);
}

test "dynamic wide character values round trip in CDR1 and XCDR2" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const sample_type = try builder.structType("DynWide", &.{
        .{ .name = "code", .type = &wchar_type },
        .{ .name = "text", .type = &wstring_type },
    });
    const values = [_]Value{
        .{ .wchar = 0x4F60 },
        .{ .wstring = &.{ 0x4F60, 0x597D } },
    };
    const sample = Value{ .struct_value = &values };

    for ([_]cdr.RepresentationIdentifier{ .cdr_le, .cdr2_le, .cdr_be }) |representation| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try encode(allocator, &buf, sample_type, sample, representation);
        var data = try decode(allocator, sample_type, buf.items);
        defer data.deinit();
        const code = data.field("code").?;
        try testing.expectEqual(@as(u16, 0x4F60), code.wchar);
        const text = data.field("text").?;
        try testing.expectEqualSlices(u16, &.{ 0x4F60, 0x597D }, text.wstring);
    }
}

test "dynamic bounded wstring advertises its bound and enforces it" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const wtext = try builder.wstringType(8);
    const sample_type = try builder.structType("DynBoundedWide", &.{
        .{ .name = "text", .type = wtext },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    const root = try collectType(&ctx, allocator, sample_type);
    ctx.types.items[root].struct_type.name = "DynBoundedWide";
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);
    const parsed = xtypes_mod.parseMinimalStruct(owned.objects[0]).?;
    try testing.expectEqual(@as(usize, 1), parsed.count);
    try testing.expectEqual(xtypes_mod.TI_STRING16_SMALL, parsed.nodes[parsed.members[0].type_node].kind);
    try testing.expectEqual(@as(u32, 8), parsed.nodes[parsed.members[0].type_node].bound);

    const long = [_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const values = [_]Value{.{ .wstring = &long }};
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try testing.expectError(error.ValueOutOfRange, encode(
        allocator,
        &buf,
        sample_type,
        .{ .struct_value = &values },
        .cdr_le,
    ));
}

test "runtime float128 TypeInformation matches the comptime builder" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const sample = try builder.structType("DynWideFloat", &.{
        .{ .name = "value", .type = &float128_type },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    const root = try collectType(&ctx, allocator, sample);
    ctx.types.items[root].struct_type.name = "DynWideFloat";
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);

    const ComptimeSample = struct { value: f128 };
    const set = xtypes_mod.buildTypeSet(ComptimeSample, &.{}, "DynWideFloat").?;
    try testing.expectEqualSlices(u8, set.minimal[0].slice(), owned.objects[0]);
    try testing.expectEqualSlices(u8, &set.hashes[0], &owned.hashes[0]);
}

test "dynamic float128 values round trip" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const sample_type = try builder.structType("DynWideFloatValue", &.{
        .{ .name = "value", .type = &float128_type },
    });
    const values = [_]Value{.{ .float128 = 1.5 }};
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try encode(allocator, &buf, sample_type, .{ .struct_value = &values }, .cdr_le);
    var data = try decode(allocator, sample_type, buf.items);
    defer data.deinit();
    try testing.expectEqual(@as(f128, 1.5), data.field("value").?.float128);
}

test "runtime type max size matches the comptime size" {
    const allocator = testing.allocator;
    var builder = TypeBuilder.init(allocator);
    defer builder.deinit();
    const sample_type = try builder.structType("DynTypeSize", &.{
        .{ .name = "id", .type = &uint32_type },
        .{ .name = "flag", .type = &boolean_type },
        .{ .name = "big", .type = &uint64_type },
    });
    var ctx = CollectedTypes{};
    defer ctx.deinit(allocator);
    _ = try collectType(&ctx, allocator, sample_type);
    var owned = (try xtypes_mod.buildRuntimeOwned(allocator, ctx.types.items)).?;
    defer owned.deinit(allocator);

    const ComptimeSample = struct { id: u32, flag: bool, big: u64 };
    const expected = cdr.maxSerializedSize(ComptimeSample).? + 4;
    try testing.expectEqual(expected, owned.type_max_size);

    const with_string = try builder.structType("DynTypeSizeString", &.{
        .{ .name = "id", .type = &uint32_type },
        .{ .name = "label", .type = &string_type },
    });
    var string_ctx = CollectedTypes{};
    defer string_ctx.deinit(allocator);
    _ = try collectType(&string_ctx, allocator, with_string);
    var string_owned = (try xtypes_mod.buildRuntimeOwned(allocator, string_ctx.types.items)).?;
    defer string_owned.deinit(allocator);
    try testing.expectEqual(@as(u32, 0), string_owned.type_max_size);
}
