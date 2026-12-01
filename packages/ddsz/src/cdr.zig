//! OMG CDR (Common Data Representation) codec.
//!
//! This implements the CDR1 "plain" encoding used by DDS/RTPS serialized
//! payloads and by RTPS ParameterList values. Alignment is relative to the
//! start of the CDR stream (`origin`), not to the enclosing packet, which is
//! exactly what the DDS-XTypes specification requires.
//!
//! The codec is allocation-light: encoding appends into a caller-owned
//! `std.ArrayList(u8)` (which can be reused across samples), and decoding
//! borrows from the input buffer except for `decodeAlloc` of variable-length
//! sequences.

const std = @import("std");
const member_ids = @import("dds/xtypes/member_ids.zig");
pub const framing = @import("cdr/framing.zig");
pub const CollectionProfile = @import("cdr/collection_profile.zig").CollectionProfile;

test {
    _ = @import("cdr/collections_tests.zig");
}
pub const Endian = std.builtin.Endian;

pub const Version = enum { v1, v2 };

pub const Error = error{
    EndOfBuffer,
    InvalidBoolean,
    InvalidString,
    InvalidSubmessage,
    Overflow,
    UnsupportedType,
    OutOfMemory,
    /// A mutable member marked must-understand is unknown to this type.
    UnknownMustUnderstandMember,
};

/// Explicit CDR string wrapper. A bare `[]const u8` is a sequence of octets;
/// `Str` is a NUL-terminated string with a 32-bit length prefix.
pub const Str = struct {
    value: []const u8,
};

/// Explicit CDR wide-character wrapper (IDL `wchar`). The value is one
/// 16-bit code unit serialized with 2-byte alignment.
pub const WChar = struct {
    value: u16,
};

/// Explicit CDR wide-string wrapper (IDL `wstring`). The wire form is a
/// 32-bit element count followed by 16-bit code units. Writes include the
/// terminating NUL in the count (OMG CDR); reads also accept encoders that
/// omit it, matching Fast-CDR 2.x.
pub const WStr = struct {
    value: []const u16,
};

/// Explicit CDR bounded string (`string<N>`). The wire encoding is identical
/// to `Str`; the bound is carried in the XTypes TypeObject.
pub fn BoundedStr(comptime bound: u32) type {
    return struct {
        pub const xtypes_string_bound = bound;
        value: []const u8,
    };
}

/// Explicit CDR bounded wide string (`wstring<N>`).
pub fn BoundedWStr(comptime bound: u32) type {
    return struct {
        pub const xtypes_string_bound = bound;
        pub const xtypes_string_wide = true;
        value: []const u16,
    };
}

pub fn stringBound(comptime T: type) ?u32 {
    if (@typeInfo(T) != .@"struct") return null;
    if (!@hasDecl(T, "xtypes_string_bound")) return null;
    return T.xtypes_string_bound;
}

pub fn isWideStringWrapper(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    return @hasDecl(T, "xtypes_string_wide");
}

/// Mask a bitset bitfield value to its declared width. Bitsets are serialized
/// as their holder type, but only the low `bits` bits are meaningful.
pub fn maskToBits(comptime T: type, value: T, comptime bits: u16) T {
    if (T == bool) return value;
    const width = @bitSizeOf(T);
    if (bits >= width) return value;
    const U = std.meta.Int(.unsigned, width);
    const raw: U = @bitCast(value);
    const mask = (@as(U, 1) << @intCast(bits)) - 1;
    return @bitCast(raw & mask);
}

fn alignForward(offset: usize, alignment: usize) usize {
    const remainder = offset % alignment;
    return if (remainder == 0) offset else offset + (alignment - remainder);
}

fn unionDiscriminatorInt(comptime D: type, value: D) i64 {
    return switch (@typeInfo(D)) {
        .@"enum" => @intFromEnum(value),
        .int => @intCast(value),
        else => @compileError("union discriminator must be an integer or enum"),
    };
}

fn unionSelectField(comptime info: anytype, disc: i64) ?[]const u8 {
    var default_field: ?[]const u8 = null;
    inline for (info.cases) |case| {
        if (case.is_default) default_field = case.field;
        inline for (case.labels) |label| {
            if (disc == label) return case.field;
        }
    }
    return default_field;
}

/// XTypes member id for a struct field. Explicit `@id` values are carried by
/// an `xtypes_member_ids` declaration; otherwise the declaration order is
/// used.
fn isNonSerialized(comptime T: type, comptime name: []const u8) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!@hasDecl(T, "xtypes_non_serialized")) return false;
    inline for (T.xtypes_non_serialized) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn mustUnderstand(comptime T: type, comptime name: []const u8) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!@hasDecl(T, "xtypes_must_understand")) return false;
    inline for (T.xtypes_must_understand) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn memberId(comptime T: type, comptime index: usize) u32 {
    return member_ids.get(T, index, @typeInfo(T).@"struct".fields[index].name);
}

/// XCDR2 arrays flatten dimensions and delimit non-primitive element types.
fn elementIsPrimitive(comptime T: type, profile: CollectionProfile) bool {
    if (T == WChar) return true;
    const info = @typeInfo(T);
    if (info == .@"struct" and @hasDecl(T, "xtypes_alias_target")) return elementIsPrimitive(T.xtypes_alias_target, profile);
    if (info == .@"struct" and info.@"struct".layout == .@"packed" and info.@"struct".backing_integer != null) {
        inline for (info.@"struct".fields) |field| {
            if (field.is_comptime or (field.name.len != 0 and field.name[0] == '_')) continue;
            if (field.type != bool) return false;
        }
        return profile == .fast_cdr_2;
    }
    return switch (info) {
        .bool, .int, .float => true,
        .@"enum" => profile == .fast_cdr_2,
        else => false,
    };
}

fn arrayHasDelimiter(comptime T: type, profile: CollectionProfile) bool {
    const info = @typeInfo(T);
    if (info == .array) return arrayHasDelimiter(info.array.child, profile);
    if (info == .@"struct" and @hasDecl(T, "xtypes_alias_target")) return arrayHasDelimiter(T.xtypes_alias_target, profile);
    return !elementIsPrimitive(T, profile);
}

fn mapHasDelimiter(comptime Key: type, comptime Value: type, profile: CollectionProfile) bool {
    if (profile == .fast_cdr_2) return !elementIsPrimitive(Value, profile);
    return !elementIsPrimitive(Key, profile) or !elementIsPrimitive(Value, profile);
}

const ScalarLayout = struct { size: usize, alignment: usize };

/// Only scalar layouts whose Zig memory representation is the CDR value.
fn scalarLayout(comptime T: type) ?ScalarLayout {
    if (T == WChar) return .{ .size = 2, .alignment = 2 };
    return switch (@typeInfo(T)) {
        .bool => .{ .size = 1, .alignment = 1 },
        .int => |info| switch (info.bits) {
            8, 16, 32, 64 => .{ .size = info.bits / 8, .alignment = info.bits / 8 },
            else => null,
        },
        .float => |info| switch (info.bits) {
            32, 64 => .{ .size = info.bits / 8, .alignment = info.bits / 8 },
            128 => .{ .size = 16, .alignment = 8 },
            else => null,
        },
        else => null,
    };
}

fn flatScalarField(comptime T: type) bool {
    if (scalarLayout(T) != null) return true;
    return switch (@typeInfo(T)) {
        .array => |a| scalarLayout(a.child) != null,
        .pointer => |p| p.size == .slice and scalarLayout(p.child) != null,
        else => false,
    };
}

fn flatScalarStruct(comptime T: type) bool {
    for (@typeInfo(T).@"struct".fields) |field| {
        if (field.is_comptime or isNonSerialized(T, field.name)) continue;
        if (!flatScalarField(field.type)) return false;
    }
    return true;
}

fn sequenceLengthCode(comptime Element: type, profile: CollectionProfile) u3 {
    if (!elementIsPrimitive(Element, profile)) return 5;
    const size = @sizeOf(Element);
    return switch (size) {
        1 => 5,
        4 => 6,
        8 => 7,
        else => 4,
    };
}

fn maxSizeAt(comptime T: type, offset: usize, depth: usize) ?usize {
    if (depth > 64) return null;
    return switch (@typeInfo(T)) {
        .bool => alignForward(offset, 1) + 1,
        .int => |i| blk: {
            const size = @divExact(i.bits, 8);
            break :blk alignForward(offset, size) + size;
        },
        .float => |f| switch (f.bits) {
            32 => alignForward(offset, 4) + 4,
            64 => alignForward(offset, 8) + 8,
            128 => alignForward(offset, 8) + 16,
            else => null,
        },
        .@"enum" => |e| maxSizeAt(e.tag_type, offset, depth + 1),
        .@"struct" => |s| {
            if (T == WChar) return alignForward(offset, 2) + 2;
            if (T == Str or T == WStr) return null;
            if (comptime stringBound(T) != null) return null;
            if (@hasDecl(T, "xtypes_union")) {
                const union_info = T.xtypes_union;
                if (comptime union_info.extensibility != .final) return null;
                const tag_end = maxSizeAt(union_info.discriminator, offset, depth + 1) orelse return null;
                var max_end = tag_end;
                inline for (union_info.cases) |case| {
                    const Payload = @FieldType(T, "payload");
                    const end = maxSizeAt(@FieldType(Payload, case.field), tag_end, depth + 1) orelse return null;
                    if (end > max_end) max_end = end;
                }
                return max_end;
            }
            if (@hasDecl(T, "xtypes_sequence")) return null;
            if (@hasDecl(T, "xtypes_map")) return null;
            if (@hasDecl(T, "xtypes_enum_inner")) return maxSizeAt(T.xtypes_enum_inner, offset, depth + 1);
            if (@hasDecl(T, "xtypes_bitset_fields")) {
                var current = offset;
                inline for (T.xtypes_bitset_fields) |entry| {
                    if (entry.name.len == 0) continue;
                    const Holder = @FieldType(T, entry.name);
                    current = maxSizeAt(Holder, current, depth + 1) orelse return null;
                }
                return current;
            }
            if (@hasDecl(T, "xtypes_mutable_inner")) return maxSizeAt(T.xtypes_mutable_inner, offset, depth + 1);
            if (@hasDecl(T, "xtypes_extensible_inner")) return maxSizeAt(T.xtypes_extensible_inner, offset, depth + 1);
            if (s.layout == .@"packed") {
                const Backing = s.backing_integer orelse return null;
                return maxSizeAt(Backing, offset, depth + 1);
            }
            var current = offset;
            inline for (s.fields) |field| {
                if (field.is_comptime) continue;
                if (comptime isNonSerialized(T, field.name)) continue;
                // Optional members are XCDR2-only and add a presence byte.
                if (@typeInfo(field.type) == .optional) return null;
                current = maxSizeAt(field.type, current, depth + 1) orelse return null;
            }
            return current;
        },
        .array => |a| {
            var current = offset;
            var index: usize = 0;
            while (index < a.len) : (index += 1) {
                current = maxSizeAt(a.child, current, depth + 1) orelse return null;
            }
            return current;
        },
        .@"union" => |u| {
            const tag_end = maxSizeAt(u.tag_type orelse return null, offset, depth + 1) orelse return null;
            var max_end = tag_end;
            inline for (u.fields) |field| {
                const end = maxSizeAt(field.type, tag_end, depth + 1) orelse return null;
                if (end > max_end) max_end = end;
            }
            return max_end;
        },
        // Slices, optional members and pointers are variable-size.
        .pointer, .optional => null,
        else => null,
    };
}

/// Maximum XCDR1 serialized size of a fixed-size type, excluding the
/// 4-byte encapsulation header. Returns null for types containing strings,
/// sequences, maps or optional members.
pub fn maxSerializedSize(comptime T: type) ?u32 {
    const end = maxSizeAt(T, 0, 0) orelse return null;
    return std.math.cast(u32, end) orelse null;
}

/// XCDR2 mutable member length code (XTypes 1.3 §7.4.3.4.2).
fn mutableLengthCode(comptime T: type, profile: CollectionProfile) u3 {
    if (comptime stringBound(T)) |_| return if (isWideStringWrapper(T)) 4 else 5;
    if (T == Str) return 5;
    // A wstring's length prefix counts 16-bit units, so use the explicit
    // NEXTINT byte length instead of the string length code.
    if (T == WStr) return 4;
    if (T == WChar) return 1;
    return switch (@typeInfo(T)) {
        .bool => 0,
        .int => |i| switch (i.bits) {
            8 => 0,
            16 => 1,
            32 => 2,
            64 => 3,
            else => 4,
        },
        .float => |f| switch (f.bits) {
            32 => 2,
            64 => 3,
            else => 4,
        },
        .@"enum" => |e| switch (@bitSizeOf(e.tag_type)) {
            8 => 0,
            16 => 1,
            32 => 2,
            64 => 3,
            else => 4,
        },
        .optional => |o| mutableLengthCode(o.child, profile),
        .pointer => |p| if (p.size == .slice) sequenceLengthCode(p.child, profile) else 4,
        .array => if (arrayHasDelimiter(T, profile)) 5 else 4,
        .@"struct" => |s| blk: {
            if (@hasDecl(T, "xtypes_sequence")) break :blk sequenceLengthCode(T.xtypes_sequence.element, profile);
            if (@hasDecl(T, "xtypes_map")) break :blk if (mapHasDelimiter(T.xtypes_map.key, T.xtypes_map.value, profile)) 5 else 4;
            if (@hasDecl(T, "xtypes_union")) break :blk 4;
            if (@hasDecl(T, "xtypes_alias_target")) break :blk mutableLengthCode(T.xtypes_alias_target, profile);
            if (s.layout == .@"packed") {
                if (s.backing_integer) |backing| {
                    break :blk switch (@bitSizeOf(backing)) {
                        8 => 0,
                        16 => 1,
                        32 => 2,
                        64 => 3,
                        else => 4,
                    };
                }
            }
            break :blk 4;
        },
        else => 4,
    };
}

/// Representation identifiers from DDS-XTypes 1.3, Table 3.
pub const RepresentationIdentifier = enum(u16) {
    cdr_be = 0x0000,
    cdr_le = 0x0001,
    pl_cdr_be = 0x0002,
    pl_cdr_le = 0x0003,
    cdr2_be = 0x0006,
    cdr2_le = 0x0007,
    d_cdr2_be = 0x0008,
    d_cdr2_le = 0x0009,
    pl_cdr2_be = 0x000a,
    pl_cdr2_le = 0x000b,

    pub fn endian(self: RepresentationIdentifier) Endian {
        return switch (self) {
            .cdr_be, .pl_cdr_be, .cdr2_be, .d_cdr2_be, .pl_cdr2_be => .big,
            else => .little,
        };
    }

    pub fn version(self: RepresentationIdentifier) Version {
        return switch (self) {
            .cdr2_be, .cdr2_le, .d_cdr2_be, .d_cdr2_le, .pl_cdr2_be, .pl_cdr2_le => .v2,
            else => .v1,
        };
    }
};

pub const EncapsulationHeader = struct {
    representation: RepresentationIdentifier,
    options: u16,
};

pub const ENCAPSULATION_SIZE: usize = 4;

/// Write the 4-byte encapsulation header and return the encoder positioned at
/// the first body octet.
pub fn beginEncapsulated(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    representation: RepresentationIdentifier,
) Error!Encoder {
    try buf.appendSlice(gpa, &.{
        @intCast(@intFromEnum(representation) >> 8),
        @intCast(@intFromEnum(representation) & 0xff),
        0,
        0,
    });
    return Encoder.initWithVersion(gpa, buf, representation.endian(), representation.version());
}

/// Parse the encapsulation header of a serialized payload.
pub fn parseEncapsulation(data: []const u8) Error!EncapsulationHeader {
    if (data.len < ENCAPSULATION_SIZE) return error.EndOfBuffer;
    const repr = (@as(u16, data[0]) << 8) | data[1];
    const representation = std.enums.fromInt(RepresentationIdentifier, repr) orelse
        return error.UnsupportedType;
    return .{
        .representation = representation,
        .options = (@as(u16, data[2]) << 8) | data[3],
    };
}

pub const Encoder = struct {
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    endian: Endian,
    version: Version,
    origin: usize,
    collection_profile: CollectionProfile = .standard,

    pub fn init(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), endian: Endian) Encoder {
        return initWithVersion(gpa, buf, endian, .v1);
    }

    pub fn initWithVersion(
        gpa: std.mem.Allocator,
        buf: *std.ArrayList(u8),
        endian: Endian,
        version: Version,
    ) Encoder {
        return .{ .gpa = gpa, .buf = buf, .endian = endian, .version = version, .origin = buf.items.len };
    }

    pub fn initWithProfile(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), endian: Endian, version: Version, profile: CollectionProfile) Encoder {
        var enc = initWithVersion(gpa, buf, endian, version);
        enc.collection_profile = profile;
        return enc;
    }

    pub fn position(self: *const Encoder) usize {
        return self.buf.items.len - self.origin;
    }

    pub fn padTo(self: *Encoder, alignment: usize) Error!void {
        const effective = if (self.version == .v2 and alignment > 4) @as(usize, 4) else alignment;
        const rel = self.buf.items.len - self.origin;
        const rem = rel % effective;
        if (rem != 0) try self.buf.appendNTimes(self.gpa, 0, effective - rem);
    }

    pub fn writeRaw(self: *Encoder, bytes: []const u8) Error!void {
        try self.buf.appendSlice(self.gpa, bytes);
    }

    pub fn writeU8(self: *Encoder, value: u8) Error!void {
        try self.buf.append(self.gpa, value);
    }

    pub fn writeI8(self: *Encoder, value: i8) Error!void {
        try self.buf.append(self.gpa, @bitCast(value));
    }

    pub fn writeBool(self: *Encoder, value: bool) Error!void {
        try self.buf.append(self.gpa, @intFromBool(value));
    }

    fn writeIntT(self: *Encoder, comptime T: type, value: T) Error!void {
        const n = @divExact(@typeInfo(T).int.bits, 8);
        try self.padTo(@sizeOf(T));
        const start = self.buf.items.len;
        try self.buf.resize(self.gpa, start + n);
        std.mem.writeInt(T, self.buf.items[start..][0..n], value, self.endian);
    }

    pub fn writeU16(self: *Encoder, value: u16) Error!void {
        try self.writeIntT(u16, value);
    }

    pub fn writeI16(self: *Encoder, value: i16) Error!void {
        try self.writeIntT(i16, value);
    }

    pub fn writeU32(self: *Encoder, value: u32) Error!void {
        try self.writeIntT(u32, value);
    }

    pub fn writeI32(self: *Encoder, value: i32) Error!void {
        try self.writeIntT(i32, value);
    }

    pub fn writeU64(self: *Encoder, value: u64) Error!void {
        try self.writeIntT(u64, value);
    }

    pub fn writeI64(self: *Encoder, value: i64) Error!void {
        try self.writeIntT(i64, value);
    }

    pub fn writeF32(self: *Encoder, value: f32) Error!void {
        try self.writeU32(@bitCast(value));
    }

    pub fn writeF64(self: *Encoder, value: f64) Error!void {
        try self.writeU64(@bitCast(value));
    }

    /// Write an IEEE 754 binary128 value (IDL `long double`). The value is
    /// 16 bytes with 8-byte alignment in XCDR1 and the XCDR2 4-byte cap.
    pub fn writeF128(self: *Encoder, value: f128) Error!void {
        try self.padTo(8);
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(u128, &bytes, @bitCast(value), self.endian);
        try self.writeRaw(&bytes);
    }

    pub fn writeString(self: *Encoder, value: []const u8) Error!void {
        if (value.len >= std.math.maxInt(u32)) return error.Overflow;
        try self.padTo(4);
        try self.writeU32(@intCast(value.len + 1));
        try self.writeRaw(value);
        try self.writeU8(0);
    }

    /// Write one 16-bit wide character (IDL `wchar`).
    pub fn writeWChar(self: *Encoder, value: u16) Error!void {
        try self.writeU16(value);
    }

    /// Write an IDL `wstring`: a 32-bit count including the terminating NUL,
    /// then the code units and the NUL.
    pub fn writeWString(self: *Encoder, value: []const u16) Error!void {
        if (value.len >= std.math.maxInt(u32)) return error.Overflow;
        try self.padTo(4);
        try self.writeU32(@intCast(value.len + 1));
        for (value) |unit| try self.writeU16(unit);
        try self.writeU16(0);
    }

    /// Encode any supported value. Struct fields are encoded in declaration
    /// order, which is the CDR member order.
    pub fn write(self: *Encoder, value: anytype) Error!void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .bool => try self.writeBool(value),
            .int => |i| {
                const U = std.meta.Int(i.signedness, i.bits);
                try self.writeIntT(U, @bitCast(value));
            },
            .float => |f| {
                if (f.bits == 32) {
                    try self.writeF32(@floatCast(value));
                } else if (f.bits == 64) {
                    try self.writeF64(@floatCast(value));
                } else if (f.bits == 128) {
                    try self.writeF128(value);
                } else {
                    @compileError("unsupported float width");
                }
            },
            .@"enum" => |e| try self.write(@as(e.tag_type, @intFromEnum(value))),
            .@"union" => |u| {
                const tag_type = u.tag_type orelse @compileError("CDR only supports tagged unions");
                const tag = std.meta.activeTag(value);
                try self.write(@as(tag_type, tag));
                switch (value) {
                    inline else => |payload| try self.write(payload),
                }
            },
            .optional => {
                // Optional struct members are written by the struct encoder
                // (presence byte in XCDR2, implicit presence in XCDR1 and
                // mutable members). A bare optional always requires a value.
                const inner = value orelse return error.UnsupportedType;
                try self.write(inner);
            },
            .@"struct" => |s| {
                if (T == Str) {
                    try self.writeString(value.value);
                    return;
                }
                if (T == WChar) {
                    try self.writeWChar(value.value);
                    return;
                }
                if (T == WStr) {
                    try self.writeWString(value.value);
                    return;
                }
                if (comptime stringBound(T)) |_| {
                    if (comptime isWideStringWrapper(T)) {
                        try self.writeWString(value.value);
                    } else {
                        try self.writeString(value.value);
                    }
                    return;
                }
                if (@hasDecl(T, "xtypes_union")) {
                    const union_info = T.xtypes_union;
                    const extensibility = union_info.extensibility;
                    const tag = std.meta.activeTag(value.payload);
                    if (self.version == .v2 and extensibility != .final) {
                        try self.padTo(4);
                        const dheader_at = self.buf.items.len;
                        try self.writeU32(0);
                        const body_start = self.buf.items.len;
                        if (extensibility == .mutable) {
                            var disc_buf: std.ArrayList(u8) = .empty;
                            defer disc_buf.deinit(self.gpa);
                            var disc_enc = Encoder.initWithProfile(self.gpa, &disc_buf, self.endian, .v2, self.collection_profile);
                            try disc_enc.write(value.discriminator);
                            const disc_lc = mutableLengthCode(union_info.discriminator, self.collection_profile);
                            try self.writeEMHeader(.{
                                .member_id = 0,
                                .must_understand = true,
                                .length_code = @enumFromInt(disc_lc),
                                .length = @intCast(disc_buf.items.len),
                            });
                            try self.writeRaw(disc_buf.items);
                            try self.padTo(4);
                        } else {
                            try self.write(value.discriminator);
                        }
                        var wrote = false;
                        inline for (union_info.cases, 0..) |case, index| {
                            if (std.mem.eql(u8, case.field, @tagName(tag))) {
                                const Payload = @FieldType(T, "payload");
                                const CaseType = @FieldType(Payload, case.field);
                                if (extensibility == .mutable) {
                                    var case_buf: std.ArrayList(u8) = .empty;
                                    defer case_buf.deinit(self.gpa);
                                    var case_enc = Encoder.initWithProfile(self.gpa, &case_buf, self.endian, .v2, self.collection_profile);
                                    try case_enc.write(@field(value.payload, case.field));
                                    const case_lc = mutableLengthCode(CaseType, self.collection_profile);
                                    try self.writeEMHeader(.{
                                        .member_id = member_ids.get(T, index, case.field),
                                        .must_understand = false,
                                        .length_code = @enumFromInt(case_lc),
                                        .length = @intCast(case_buf.items.len),
                                    });
                                    try self.writeRaw(case_buf.items);
                                } else {
                                    try self.write(@field(value.payload, case.field));
                                }
                                wrote = true;
                            }
                        }
                        if (!wrote) return error.UnsupportedType;
                        const body_len = self.buf.items.len - body_start;
                        std.mem.writeInt(u32, self.buf.items[dheader_at..][0..4], @intCast(body_len), self.endian);
                        return;
                    }
                    try self.write(value.discriminator);
                    inline for (union_info.cases) |case| {
                        if (std.mem.eql(u8, case.field, @tagName(tag))) {
                            try self.write(@field(value.payload, case.field));
                            return;
                        }
                    }
                    return error.UnsupportedType;
                }
                if (@hasDecl(T, "xtypes_sequence")) {
                    const sequence = T.xtypes_sequence;
                    if (sequence.bound != 0 and value.items.len > sequence.bound) return error.Overflow;
                    try self.write(value.items);
                    return;
                }
                if (@hasDecl(T, "xtypes_map")) {
                    const map = T.xtypes_map;
                    if (map.bound != 0 and value.entries.len > map.bound) return error.Overflow;
                    if (value.entries.len > std.math.maxInt(u32)) return error.Overflow;
                    const header = try framing.beginWrite(self, self.version == .v2 and mapHasDelimiter(map.key, map.value, self.collection_profile));
                    try self.writeU32(@intCast(value.entries.len));
                    for (value.entries) |entry| {
                        try self.write(entry.key);
                        try self.write(entry.value);
                    }
                    try framing.endWrite(self, header);
                    return;
                }
                if (@hasDecl(T, "xtypes_enum_inner")) {
                    try self.write(value.value);
                    return;
                }
                if (@hasDecl(T, "xtypes_bitset_fields")) {
                    // IDL bitset: each named bitfield is a holder-typed field,
                    // serialized in declaration order and masked to its width.
                    const spec = T.xtypes_bitset_fields;
                    inline for (spec) |entry| {
                        if (entry.name.len == 0) continue;
                        const field_value = @field(value, entry.name);
                        try self.write(maskToBits(@TypeOf(field_value), field_value, entry.bits));
                    }
                    return;
                }
                if (@hasDecl(T, "xtypes_mutable_inner")) {
                    // XCDR2 mutable type: delimiter header, then one
                    // EMHEADER-tagged member per field. XCDR1 uses the plain
                    // final-type layout.
                    const Inner = T.xtypes_mutable_inner;
                    if (self.version != .v2) {
                        try self.write(value.value);
                        return;
                    }
                    const inner_info = @typeInfo(Inner);
                    if (inner_info != .@"struct") @compileError("mutable wrapper requires a struct");
                    try self.padTo(4);
                    const dheader_at = self.buf.items.len;
                    try self.writeU32(0);
                    const body_start = self.buf.items.len;
                    inline for (inner_info.@"struct".fields, 0..) |field, index| {
                        if (field.is_comptime) continue;
                        if (comptime isNonSerialized(Inner, field.name)) continue;
                        const is_optional = comptime @typeInfo(field.type) == .optional;
                        const present = if (is_optional) @field(value.value, field.name) != null else true;
                        if (present) {
                            var tmp: std.ArrayList(u8) = .empty;
                            defer tmp.deinit(self.gpa);
                            var member_enc = Encoder.initWithProfile(self.gpa, &tmp, self.endian, .v2, self.collection_profile);
                            const member_type = comptime if (is_optional) @typeInfo(field.type).optional.child else field.type;
                            if (comptime is_optional) {
                                try member_enc.write(@field(value.value, field.name).?);
                            } else {
                                try member_enc.write(@field(value.value, field.name));
                            }
                            const lc = mutableLengthCode(member_type, self.collection_profile);
                            const mu: u32 = if (comptime mustUnderstand(Inner, field.name)) 0x80000000 else 0;
                            try self.padTo(4);
                            try self.writeU32((memberId(Inner, index) & 0x0FFFFFFF) | (@as(u32, lc) << 28) | mu);
                            if (lc == 4) try self.writeU32(@intCast(tmp.items.len));
                            try self.writeRaw(tmp.items);
                            // The DHEADER covers only the members: trailing
                            // padding belongs to the enclosing payload and is
                            // recorded in the encapsulation options.
                        }
                    }
                    const body_len = self.buf.items.len - body_start;
                    std.mem.writeInt(u32, self.buf.items[dheader_at..][0..4], @intCast(body_len), self.endian);
                    return;
                }
                if (@hasDecl(T, "xtypes_extensible_inner")) {
                    // XCDR2 appendable type: a delimiter header precedes the
                    // body. XCDR1 has no extensibility on the wire.
                    if (self.version == .v2) {
                        try self.padTo(4);
                        const length_at = self.buf.items.len;
                        try self.writeU32(0);
                        const body_start = self.buf.items.len;
                        try self.write(value.value);
                        const body_len = self.buf.items.len - body_start;
                        std.mem.writeInt(u32, self.buf.items[length_at..][0..4], @intCast(body_len), self.endian);
                    } else {
                        try self.write(value.value);
                    }
                    return;
                }
                if (s.layout == .@"packed") {
                    // IDL bitmask/bitset values serialize as an unsigned
                    // integer of the declared bit bound.
                    const Backing = s.backing_integer orelse @compileError("packed struct requires an explicit backing integer");
                    try self.write(@as(Backing, @bitCast(value)));
                    return;
                }
                if (comptime flatScalarStruct(T)) {
                    if (self.endian == @import("builtin").cpu.arch.endian()) return self.writeNativeFlatStruct(value);
                }
                inline for (s.fields) |f| {
                    if (f.is_comptime) continue;
                    if (comptime isNonSerialized(T, f.name)) continue;
                    if (@typeInfo(f.type) == .optional) {
                        if (self.version == .v2) {
                            const opt = @field(value, f.name);
                            try self.writeBool(opt != null);
                            if (opt) |inner| try self.write(inner);
                        } else {
                            // XCDR1 cannot represent absent members.
                            const opt = @field(value, f.name) orelse return error.UnsupportedType;
                            try self.write(opt);
                        }
                    } else {
                        try self.write(@field(value, f.name));
                    }
                }
            },
            .array => {
                const header = try framing.beginWrite(self, self.version == .v2 and arrayHasDelimiter(T, self.collection_profile));
                try self.writeArrayElements(value);
                try framing.endWrite(self, header);
            },
            .pointer => |p| {
                if (p.size == .one) {
                    switch (@typeInfo(p.child)) {
                        .array => {
                            try self.write(value.*);
                            return;
                        },
                        else => {},
                    }
                }
                if (p.size != .slice) @compileError("CDR only supports slice pointers");
                if (value.len > std.math.maxInt(u32)) return error.Overflow;
                const header = try framing.beginWrite(self, self.version == .v2 and !elementIsPrimitive(p.child, self.collection_profile));
                try self.writeU32(@intCast(value.len));
                try self.writeSequenceElements(value);
                try framing.endWrite(self, header);
            },
            else => @compileError("unsupported CDR type: " ++ @typeName(T)),
        }
    }

    fn writeArrayElements(self: *Encoder, value: anytype) Error!void {
        const child = @typeInfo(@TypeOf(value)).array.child;
        if (comptime scalarLayout(child) != null) return self.writeSequenceElements(value[0..]);
        for (value) |item| {
            if (@typeInfo(child) == .array) try self.writeArrayElements(item) else try self.write(item);
        }
    }

    fn writeSequenceElements(self: *Encoder, values: anytype) Error!void {
        const pointer = @typeInfo(@TypeOf(values)).pointer;
        const Element = if (pointer.size == .one) @typeInfo(pointer.child).array.child else pointer.child;
        const elements: []const Element = values;
        if (comptime scalarLayout(Element)) |layout| {
            if (elements.len == 0) return;
            try self.padTo(layout.alignment);
            const data = std.mem.sliceAsBytes(elements);
            if (layout.size == 1 or self.endian == @import("builtin").cpu.arch.endian()) {
                try self.writeRaw(data);
            } else {
                const at = self.buf.items.len;
                try self.buf.resize(self.gpa, at + data.len);
                for (0..elements.len) |index| {
                    inline for (0..layout.size) |byte| self.buf.items[at + index * layout.size + byte] = data[index * layout.size + layout.size - byte - 1];
                }
            }
        } else {
            for (elements) |item| try self.write(item);
        }
    }

    fn alignedOffset(self: *const Encoder, offset: usize, alignment: usize) usize {
        const effective = if (self.version == .v2) @min(alignment, 4) else alignment;
        return self.origin + std.mem.alignForward(usize, offset - self.origin, effective);
    }

    fn flatFieldEnd(self: *const Encoder, comptime T: type, value: T, initial: usize) Error!usize {
        if (comptime scalarLayout(T)) |layout| return std.math.add(usize, self.alignedOffset(initial, layout.alignment), layout.size);
        const info = @typeInfo(T);
        const Element = if (info == .array) info.array.child else info.pointer.child;
        const layout = comptime scalarLayout(Element).?;
        var cursor = initial;
        if (info == .pointer) {
            if (value.len > std.math.maxInt(u32)) return error.Overflow;
            cursor = try std.math.add(usize, self.alignedOffset(cursor, 4), 4);
        }
        if (value.len != 0) cursor = try std.math.add(usize, self.alignedOffset(cursor, layout.alignment), try std.math.mul(usize, value.len, layout.size));
        return cursor;
    }

    fn padFlat(self: *Encoder, cursor: usize, alignment: usize) usize {
        const aligned = self.alignedOffset(cursor, alignment);
        @memset(self.buf.items[cursor..aligned], 0);
        return aligned;
    }

    /// Plain scalar structs can reserve the whole body once. Field values
    /// remain independent of Zig's struct layout and retain CDR alignment.
    fn writeNativeFlatStruct(self: *Encoder, value: anytype) Error!void {
        const T = @TypeOf(value);
        const fields = @typeInfo(T).@"struct".fields;
        const initial = self.buf.items.len;
        var end = initial;
        inline for (fields) |field| {
            if (comptime field.is_comptime or isNonSerialized(T, field.name)) continue;
            end = try self.flatFieldEnd(field.type, @field(value, field.name), end);
        }
        try self.buf.resize(self.gpa, end);
        var cursor = initial;
        inline for (fields) |field| {
            if (comptime field.is_comptime or isNonSerialized(T, field.name)) continue;
            const field_value = @field(value, field.name);
            if (comptime scalarLayout(field.type)) |layout| {
                cursor = self.padFlat(cursor, layout.alignment);
                @memcpy(self.buf.items[cursor..][0..layout.size], std.mem.asBytes(&field_value));
                cursor += layout.size;
            } else {
                const info = @typeInfo(field.type);
                const Element = if (info == .array) info.array.child else info.pointer.child;
                const layout = comptime scalarLayout(Element).?;
                const elements: []const Element = if (info == .array) field_value[0..] else field_value;
                if (info == .pointer) {
                    cursor = self.padFlat(cursor, 4);
                    std.mem.writeInt(u32, self.buf.items[cursor..][0..4], @intCast(elements.len), self.endian);
                    cursor += 4;
                }
                if (elements.len != 0) {
                    cursor = self.padFlat(cursor, layout.alignment);
                    const bytes = std.mem.sliceAsBytes(elements);
                    @memcpy(self.buf.items[cursor..][0..bytes.len], bytes);
                    cursor += bytes.len;
                }
            }
        }
    }

    /// XCDR2 delimiter header: a 32-bit body length.
    pub fn writeDHeader(self: *Encoder, body_len: u32) Error!void {
        try self.writeU32(body_len);
    }

    /// XCDR2 mutable member header.
    pub fn writeEMHeader(self: *Encoder, header: EMHeader) Error!void {
        var word: u32 = header.member_id & 0x0FFFFFFF;
        if (header.must_understand) word |= 0x80000000;
        word |= @as(u32, @intFromEnum(header.length_code)) << 28;
        try self.writeU32(word);
        if (header.length_code == .next_int) try self.writeU32(header.length);
    }
};

/// XCDR2 mutable member length codes (XTypes 1.3 §7.4.3.4.2).
pub const LengthCode = enum(u3) {
    /// Member is 1/2/4/8 bytes and the length is not serialized.
    one = 0,
    two = 1,
    four = 2,
    eight = 3,
    /// A 32-bit member length follows the EMHEADER.
    next_int = 4,
    /// The length is the first 4 bytes of the member data.
    also_next_int = 5,
    /// The length is the first 4 bytes (element count) multiplied by 4.
    also_next_int4 = 6,
    /// The length is the first 4 bytes (element count) multiplied by 8.
    also_next_int8 = 7,
};

/// XCDR2 mutable member header: bit 31 must-understand, bits 28-30 length
/// code, bits 0-27 member id.
pub const EMHeader = struct {
    member_id: u32,
    must_understand: bool = false,
    length_code: LengthCode = .next_int,
    /// Only meaningful for `.next_int`, where it is read from the stream.
    length: u32 = 0,
};

pub const Decoder = struct {
    collection_profile: CollectionProfile = .standard,
    data: []const u8,
    pos: usize,
    endian: Endian,
    version: Version,
    origin: usize,

    pub fn init(data: []const u8, endian: Endian) Decoder {
        return initWithVersion(data, endian, .v1);
    }

    pub fn initWithVersion(data: []const u8, endian: Endian, version: Version) Decoder {
        return .{ .data = data, .pos = 0, .endian = endian, .version = version, .origin = 0 };
    }

    pub fn position(self: *const Decoder) usize {
        return self.pos - self.origin;
    }

    pub fn initWithProfile(data: []const u8, endian: Endian, version: Version, profile: CollectionProfile) Decoder {
        var dec = initWithVersion(data, endian, version);
        dec.collection_profile = profile;
        return dec;
    }

    pub fn remaining(self: *const Decoder) usize {
        return self.data.len - self.pos;
    }

    pub fn padTo(self: *Decoder, alignment: usize) Error!void {
        const effective = if (self.version == .v2 and alignment > 4) @as(usize, 4) else alignment;
        const rel = self.pos - self.origin;
        const rem = rel % effective;
        if (rem != 0) {
            const pad = effective - rem;
            if (self.pos + pad > self.data.len) return error.EndOfBuffer;
            self.pos += pad;
        }
    }

    pub fn readRaw(self: *Decoder, len: usize) Error![]const u8 {
        if (self.pos + len > self.data.len) return error.EndOfBuffer;
        const out = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return out;
    }

    pub fn readU8(self: *Decoder) Error!u8 {
        if (self.pos + 1 > self.data.len) return error.EndOfBuffer;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    pub fn readI8(self: *Decoder) Error!i8 {
        return @bitCast(try self.readU8());
    }

    pub fn readBool(self: *Decoder) Error!bool {
        return switch (try self.readU8()) {
            0 => false,
            1 => true,
            else => error.InvalidBoolean,
        };
    }

    fn readIntT(self: *Decoder, comptime T: type) Error!T {
        const n = @divExact(@typeInfo(T).int.bits, 8);
        try self.padTo(@sizeOf(T));
        if (self.pos + n > self.data.len) return error.EndOfBuffer;
        const v = std.mem.readInt(T, self.data[self.pos..][0..n], self.endian);
        self.pos += n;
        return v;
    }

    pub fn readU16(self: *Decoder) Error!u16 {
        return self.readIntT(u16);
    }

    pub fn readI16(self: *Decoder) Error!i16 {
        return self.readIntT(i16);
    }

    pub fn readU32(self: *Decoder) Error!u32 {
        return self.readIntT(u32);
    }

    pub fn readI32(self: *Decoder) Error!i32 {
        return self.readIntT(i32);
    }

    pub fn readU64(self: *Decoder) Error!u64 {
        return self.readIntT(u64);
    }

    pub fn readI64(self: *Decoder) Error!i64 {
        return self.readIntT(i64);
    }

    pub fn readF32(self: *Decoder) Error!f32 {
        return @bitCast(try self.readU32());
    }

    pub fn readF64(self: *Decoder) Error!f64 {
        return @bitCast(try self.readU64());
    }

    /// Read an IEEE 754 binary128 value (IDL `long double`).
    pub fn readF128(self: *Decoder) Error!f128 {
        try self.padTo(8);
        var bytes: [16]u8 = undefined;
        @memcpy(&bytes, try self.readRaw(16));
        return @bitCast(std.mem.readInt(u128, &bytes, self.endian));
    }

    /// Read a CDR string and return a slice borrowed from the input buffer.
    pub fn readString(self: *Decoder) Error![]const u8 {
        try self.padTo(4);
        const len = try self.readU32();
        if (len == 0) return error.InvalidString;
        if (len > self.remaining()) return error.EndOfBuffer;
        const bytes = self.data[self.pos .. self.pos + len];
        if (bytes[len - 1] != 0) return error.InvalidString;
        self.pos += len;
        return bytes[0 .. len - 1];
    }

    /// Read one 16-bit wide character (IDL `wchar`).
    pub fn readWChar(self: *Decoder) Error!u16 {
        return self.readU16();
    }

    /// Read an IDL `wstring`. The count is the number of 16-bit code units
    /// and may include the terminating NUL; both conventions are accepted.
    /// The result is a fresh allocation owned by the caller.
    pub fn readWStringAlloc(self: *Decoder, gpa: std.mem.Allocator) Error![]u16 {
        try self.padTo(4);
        const len = try self.readU32();
        if (len == 0) return gpa.alloc(u16, 0);
        const count: usize = len;
        if (count > self.remaining() / 2) return error.EndOfBuffer;
        const start = self.pos;
        const last = std.mem.readInt(u16, self.data[start + (count - 1) * 2 ..][0..2], self.endian);
        const visible = count - @intFromBool(last == 0);
        const units = try gpa.alloc(u16, visible);
        errdefer gpa.free(units);
        for (units) |*unit| unit.* = try self.readU16();
        if (visible != count) _ = try self.readU16();
        return units;
    }

    /// Read an XCDR2 mutable member header.
    pub fn readEMHeader(self: *Decoder) Error!EMHeader {
        const word = try self.readU32();
        var header = EMHeader{
            .member_id = word & 0x0FFFFFFF,
            .must_understand = (word & 0x80000000) != 0,
            .length_code = @enumFromInt(@as(u3, @intCast((word >> 28) & 0x7))),
        };
        if (header.length_code == .next_int) header.length = try self.readU32();
        return header;
    }

    /// Read an XCDR2 mutable struct body (after the delimiter header).
    fn readMutableStruct(self: *Decoder, comptime Inner: type) Error!Inner {
        const info = @typeInfo(Inner);
        if (info != .@"struct") @compileError("mutable wrapper requires a struct");
        const frame = try framing.Frame.enter(self, true);
        defer frame.restore(self);
        var value: Inner = defaultValue(Inner);
        var initialized = [_]bool{false} ** info.@"struct".fields.len;
        while (self.pos < self.data.len) {
            const member = try framing.Member.enter(self);
            defer member.frame.restore(self);
            var known = false;
            inline for (info.@"struct".fields, 0..) |field, index| {
                if (!field.is_comptime and !isNonSerialized(Inner, field.name) and memberId(Inner, index) == member.id) {
                    if (initialized[index]) return error.InvalidSubmessage;
                    @field(value, field.name) = try self.read(field.type);
                    initialized[index] = true;
                    known = true;
                    try member.frame.finish(self);
                }
            }
            if (!known and member.must_understand) return error.UnknownMustUnderstandMember;
            member.skip(self);
        }
        try frame.finish(self);
        return value;
    }

    /// Read an XCDR2 appendable struct body. Members the writer did not
    /// serialize (type evolution) keep their IDL `@default` values.
    fn readExtensibleStruct(self: *Decoder, comptime Inner: type) Error!Inner {
        const info = @typeInfo(Inner);
        if (info != .@"struct") @compileError("appendable wrapper requires a struct");
        const body_len = try self.readU32();
        const body_end = self.pos + body_len;
        if (body_end > self.data.len) return error.EndOfBuffer;
        var value: Inner = defaultValue(Inner);
        var active = true;
        inline for (info.@"struct".fields) |field| {
            if (field.is_comptime) continue;
            if (comptime isNonSerialized(Inner, field.name)) continue;
            if (active) {
                if (self.pos >= body_end) {
                    active = false;
                } else {
                    if (@typeInfo(field.type) == .optional) {
                        const present = try self.readBool();
                        @field(value, field.name) = if (present)
                            try self.read(@typeInfo(field.type).optional.child)
                        else
                            null;
                    } else {
                        @field(value, field.name) = try self.read(field.type);
                    }
                    if (self.pos > body_end) return error.EndOfBuffer;
                }
            }
        }
        self.pos = body_end;
        return value;
    }

    /// Decode a value that may contain variable-length sequences.
    pub fn readAlloc(self: *Decoder, comptime T: type, gpa: std.mem.Allocator) Error!T {
        return decodeAlloc(self, T, gpa);
    }

    /// Decode a value. Slices are not supported here because they require an
    /// allocator; use `decodeAlloc` for types containing sequences.
    /// Decode a custom union (`xtypes_union`). Mutable and appendable
    /// XCDR2 unions carry a DHEADER; mutable unions encode the discriminator
    /// as member 0 and the selected case as the next parameter.
    fn readCustomUnion(self: *Decoder, comptime T: type, comptime alloc: bool, gpa: std.mem.Allocator) Error!T {
        const union_info = T.xtypes_union;
        const Payload = @FieldType(T, "payload");
        const Disc = union_info.discriminator;
        const extensibility = union_info.extensibility;

        if (self.version == .v2 and extensibility != .final) {
            const body_len = try self.readU32();
            const body_end = self.pos + body_len;
            if (body_end > self.data.len) return error.EndOfBuffer;
            var disc: Disc = undefined;
            var payload: ?Payload = null;
            if (extensibility == .mutable) {
                _ = try self.readU32(); // discriminator EMHEADER (member 0)
                disc = try self.read(Disc);
                self.pos = std.mem.alignForward(usize, self.pos, 4);
                if (self.pos < body_end) {
                    const case_word = try self.readU32();
                    const lc: u3 = @intCast((case_word >> 28) & 0x7);
                    if (lc == 4) _ = try self.readU32(); // NEXTINT member length
                    const disc_value = unionDiscriminatorInt(Disc, disc);
                    if (unionSelectField(union_info, disc_value)) |field| {
                        inline for (union_info.cases, 0..) |case, index| {
                            if (std.mem.eql(u8, case.field, field)) {
                                if ((case_word & member_ids.mask) != member_ids.get(T, index, case.field)) return error.InvalidSubmessage;
                                const CaseType = @FieldType(Payload, case.field);
                                const case_value = if (comptime alloc)
                                    try decodeAlloc(self, CaseType, gpa)
                                else
                                    try self.read(CaseType);
                                payload = @unionInit(Payload, case.field, case_value);
                            }
                        }
                    }
                }
            } else {
                disc = try self.read(Disc);
                const disc_value = unionDiscriminatorInt(Disc, disc);
                if (unionSelectField(union_info, disc_value)) |field| {
                    inline for (union_info.cases) |case| {
                        if (std.mem.eql(u8, case.field, field)) {
                            const CaseType = @FieldType(Payload, case.field);
                            const case_value = if (comptime alloc)
                                try decodeAlloc(self, CaseType, gpa)
                            else
                                try self.read(CaseType);
                            payload = @unionInit(Payload, case.field, case_value);
                        }
                    }
                }
            }
            self.pos = body_end;
            if (payload == null) {
                const disc_value = unionDiscriminatorInt(Disc, disc);
                const field = unionSelectField(union_info, disc_value) orelse return error.UnsupportedType;
                inline for (union_info.cases) |case| {
                    if (std.mem.eql(u8, case.field, field)) {
                        payload = @unionInit(Payload, case.field, std.mem.zeroes(@FieldType(Payload, case.field)));
                    }
                }
            }
            return .{ .discriminator = disc, .payload = payload orelse return error.UnsupportedType };
        }

        // Final layout (also used for XCDR1).
        const disc = try self.read(Disc);
        const disc_value = unionDiscriminatorInt(Disc, disc);
        const field = unionSelectField(union_info, disc_value) orelse return error.UnsupportedType;
        inline for (union_info.cases) |case| {
            if (std.mem.eql(u8, case.field, field)) {
                const CaseType = @FieldType(Payload, case.field);
                const case_value = if (comptime alloc)
                    try decodeAlloc(self, CaseType, gpa)
                else
                    try self.read(CaseType);
                return .{ .discriminator = disc, .payload = @unionInit(Payload, case.field, case_value) };
            }
        }
        return error.UnsupportedType;
    }

    pub fn read(self: *Decoder, comptime T: type) Error!T {
        switch (@typeInfo(T)) {
            .bool => return try self.readBool(),
            .int => |i| {
                const U = std.meta.Int(i.signedness, i.bits);
                return @bitCast(try self.readIntT(U));
            },
            .float => |f| {
                if (f.bits == 32) return @floatCast(try self.readF32());
                if (f.bits == 64) return @floatCast(try self.readF64());
                if (f.bits == 128) return try self.readF128();
                @compileError("unsupported float width");
            },
            .@"enum" => |e| {
                const raw = try self.readIntT(e.tag_type);
                return std.enums.fromInt(T, raw) orelse error.UnsupportedType;
            },
            .@"union" => |u| {
                const tag_type = u.tag_type orelse @compileError("CDR only supports tagged unions");
                const tag = try self.read(tag_type);
                return switch (tag) {
                    inline else => |t| @unionInit(T, @tagName(t), try self.read(@FieldType(T, @tagName(t)))),
                };
            },
            .@"struct" => |s| {
                if (T == Str) return .{ .value = try self.readString() };
                if (T == WChar) return .{ .value = try self.readWChar() };
                if (T == WStr) @compileError("use decodeAlloc for wstring types");
                if (comptime stringBound(T)) |_| {
                    if (comptime isWideStringWrapper(T)) @compileError("use decodeAlloc for wstring types");
                    return .{ .value = try self.readString() };
                }
                if (@hasDecl(T, "xtypes_union")) return self.readCustomUnion(T, false, undefined);
                if (@hasDecl(T, "xtypes_sequence")) @compileError("use decodeAlloc for sequence types");
                if (@hasDecl(T, "xtypes_map")) @compileError("use decodeAlloc for map types");
                if (@hasDecl(T, "xtypes_enum_inner")) return .{ .value = try self.read(T.xtypes_enum_inner) };
                if (@hasDecl(T, "xtypes_bitset_fields")) {
                    const spec = T.xtypes_bitset_fields;
                    var value: T = undefined;
                    inline for (spec) |entry| {
                        if (entry.name.len == 0) continue;
                        const Holder = @FieldType(T, entry.name);
                        @field(value, entry.name) = maskToBits(Holder, try self.read(Holder), entry.bits);
                    }
                    return value;
                }
                if (@hasDecl(T, "xtypes_mutable_inner")) {
                    if (self.version == .v2) return .{ .value = try self.readMutableStruct(T.xtypes_mutable_inner) };
                    return .{ .value = try self.read(T.xtypes_mutable_inner) };
                }
                if (@hasDecl(T, "xtypes_extensible_inner")) {
                    if (self.version == .v2) return .{ .value = try self.readExtensibleStruct(T.xtypes_extensible_inner) };
                    return .{ .value = try self.read(T.xtypes_extensible_inner) };
                }
                if (s.layout == .@"packed") {
                    const Backing = s.backing_integer orelse @compileError("packed struct requires an explicit backing integer");
                    return @bitCast(try self.read(Backing));
                }
                var value: T = undefined;
                inline for (s.fields) |f| {
                    if (f.is_comptime) continue;
                    if (comptime isNonSerialized(T, f.name)) {
                        @field(value, f.name) = std.mem.zeroes(f.type);
                        continue;
                    }
                    if (@typeInfo(f.type) == .optional) {
                        if (self.version == .v2) {
                            const present = try self.readBool();
                            @field(value, f.name) = if (present)
                                try self.read(@typeInfo(f.type).optional.child)
                            else
                                null;
                        } else {
                            @field(value, f.name) = try self.read(@typeInfo(f.type).optional.child);
                        }
                    } else {
                        @field(value, f.name) = try self.read(f.type);
                    }
                }
                return value;
            },
            .optional => |o| return try self.read(o.child),
            .array => {
                const frame = try framing.Frame.enter(self, self.version == .v2 and arrayHasDelimiter(T, self.collection_profile));
                defer frame.restore(self);
                const value = try self.readArrayElements(T);
                try frame.finish(self);
                return value;
            },
            .pointer => |p| {
                if (p.size == .slice) @compileError("use decodeAlloc for slice types");
                @compileError("unsupported pointer type in CDR read");
            },
            else => @compileError("unsupported CDR type: " ++ @typeName(T)),
        }
    }

    fn readArrayElements(self: *Decoder, comptime T: type) Error!T {
        const array = @typeInfo(T).array;
        var value: T = undefined;
        if (comptime scalarLayout(array.child) != null) {
            try self.readScalarElements(array.child, value[0..]);
        } else {
            for (&value) |*item| {
                item.* = if (@typeInfo(array.child) == .array) try self.readArrayElements(array.child) else try self.read(array.child);
            }
        }
        return value;
    }

    fn readScalarElements(self: *Decoder, comptime Element: type, items: []Element) Error!void {
        const layout = comptime scalarLayout(Element).?;
        if (items.len == 0) return;
        try self.padTo(layout.alignment);
        const data = try self.readRaw(items.len * layout.size);
        if (comptime Element == bool) {
            for (data) |byte| if (byte > 1) return error.InvalidBoolean;
        }
        const destination = std.mem.sliceAsBytes(items);
        if (layout.size == 1 or self.endian == @import("builtin").cpu.arch.endian()) {
            @memcpy(destination, data);
        } else {
            for (0..items.len) |index| {
                inline for (0..layout.size) |byte| destination[index * layout.size + byte] = data[index * layout.size + layout.size - byte - 1];
            }
        }
    }
};

/// Decode a value that may contain variable-length sequences. The returned
/// value owns any allocations; release it with `freeDecoded`.
pub fn decodeAlloc(dec: *Decoder, comptime T: type, gpa: std.mem.Allocator) Error!T {
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice) @compileError("only slice pointers are supported");
            return try decodeSequenceAlloc(dec, p.child, 0, gpa);
        },
        .@"struct" => |s| {
            if (T == Str) {
                const str = try dec.readString();
                return .{ .value = try gpa.dupe(u8, str) };
            }
            if (T == WChar) return .{ .value = try dec.readWChar() };
            if (T == WStr) return .{ .value = try dec.readWStringAlloc(gpa) };
            if (comptime stringBound(T)) |_| {
                if (comptime isWideStringWrapper(T)) {
                    return .{ .value = try dec.readWStringAlloc(gpa) };
                }
                const str = try dec.readString();
                return .{ .value = try gpa.dupe(u8, str) };
            }
            if (@hasDecl(T, "xtypes_union")) return dec.readCustomUnion(T, true, gpa);
            if (@hasDecl(T, "xtypes_sequence")) {
                const sequence = T.xtypes_sequence;
                return .{ .items = try decodeSequenceAlloc(dec, sequence.element, sequence.bound, gpa) };
            }
            if (@hasDecl(T, "xtypes_bitset_fields")) {
                const spec = T.xtypes_bitset_fields;
                var value: T = undefined;
                inline for (spec) |entry| {
                    if (entry.name.len == 0) continue;
                    const Holder = @FieldType(T, entry.name);
                    @field(value, entry.name) = maskToBits(Holder, try dec.read(Holder), entry.bits);
                }
                return value;
            }
            if (@hasDecl(T, "xtypes_map")) {
                const map_info = T.xtypes_map;
                const frame = try framing.Frame.enter(dec, dec.version == .v2 and mapHasDelimiter(map_info.key, map_info.value, dec.collection_profile));
                defer frame.restore(dec);
                const len = try dec.readU32();
                if (map_info.bound != 0 and len > map_info.bound) return error.Overflow;
                const min_entry = comptime minimumElementSize(map_info.key, .v1, .standard, 0) + minimumElementSize(map_info.value, .v1, .standard, 0);
                if (min_entry != 0 and len > dec.remaining() / min_entry) return error.EndOfBuffer;
                const entries = try gpa.alloc(T.Entry, len);
                var initialized: usize = 0;
                errdefer {
                    for (entries[0..initialized]) |*entry| {
                        freeDecoded(map_info.key, &entry.key, gpa);
                        freeDecoded(map_info.value, &entry.value, gpa);
                    }
                    gpa.free(entries);
                }
                while (initialized < len) : (initialized += 1) {
                    const key = try decodeAlloc(dec, map_info.key, gpa);
                    errdefer freeDecoded(map_info.key, &key, gpa);
                    const val = try decodeAlloc(dec, map_info.value, gpa);
                    entries[initialized] = .{ .key = key, .value = val };
                }
                try frame.finish(dec);
                return .{ .entries = entries };
            }
            if (@hasDecl(T, "xtypes_mutable_inner")) {
                if (dec.version == .v2) return .{ .value = try decodeMutableAlloc(dec, T.xtypes_mutable_inner, gpa) };
                return .{ .value = try decodeAlloc(dec, T.xtypes_mutable_inner, gpa) };
            }
            if (@hasDecl(T, "xtypes_extensible_inner")) {
                if (dec.version == .v2) {
                    return .{ .value = try decodeExtensibleAlloc(dec, T.xtypes_extensible_inner, gpa) };
                }
                return .{ .value = try decodeAlloc(dec, T.xtypes_extensible_inner, gpa) };
            }
            if (s.layout == .@"packed") {
                const Backing = s.backing_integer orelse @compileError("packed struct requires an explicit backing integer");
                return @bitCast(try decodeAlloc(dec, Backing, gpa));
            }
            var value: T = undefined;
            inline for (s.fields, 0..) |f, i| {
                if (!f.is_comptime) {
                    if (comptime isNonSerialized(T, f.name)) {
                        @field(value, f.name) = std.mem.zeroes(f.type);
                        continue;
                    }
                    if (@typeInfo(f.type) == .optional) {
                        if (dec.version == .v2) {
                            const present = dec.readBool() catch |err| {
                                inline for (s.fields[0..i]) |prev| {
                                    if (!prev.is_comptime) freeDecoded(prev.type, &@field(value, prev.name), gpa);
                                }
                                return err;
                            };
                            if (present) {
                                @field(value, f.name) = decodeAlloc(dec, @typeInfo(f.type).optional.child, gpa) catch |err| {
                                    inline for (s.fields[0..i]) |prev| {
                                        if (!prev.is_comptime) freeDecoded(prev.type, &@field(value, prev.name), gpa);
                                    }
                                    return err;
                                };
                            } else {
                                @field(value, f.name) = null;
                            }
                        } else {
                            @field(value, f.name) = decodeAlloc(dec, @typeInfo(f.type).optional.child, gpa) catch |err| {
                                inline for (s.fields[0..i]) |prev| {
                                    if (!prev.is_comptime) freeDecoded(prev.type, &@field(value, prev.name), gpa);
                                }
                                return err;
                            };
                        }
                    } else {
                        @field(value, f.name) = decodeAlloc(dec, f.type, gpa) catch |err| {
                            inline for (s.fields[0..i]) |prev| {
                                if (!prev.is_comptime) freeDecoded(prev.type, &@field(value, prev.name), gpa);
                            }
                            return err;
                        };
                    }
                }
            }
            return value;
        },
        .optional => |o| return try decodeAlloc(dec, o.child, gpa),
        .@"union" => |u| {
            const tag_type = u.tag_type orelse @compileError("CDR only supports tagged unions");
            const tag = try decodeAlloc(dec, tag_type, gpa);
            return switch (tag) {
                inline else => |t| @unionInit(T, @tagName(t), try decodeAlloc(dec, @FieldType(T, @tagName(t)), gpa)),
            };
        },
        .array => {
            const frame = try framing.Frame.enter(dec, dec.version == .v2 and arrayHasDelimiter(T, dec.collection_profile));
            defer frame.restore(dec);
            const value = try decodeArrayElements(dec, T, gpa);
            errdefer freeDecoded(T, &value, gpa);
            try frame.finish(dec);
            return value;
        },
        else => return dec.read(T),
    }
}

fn decodeArrayElements(dec: *Decoder, comptime T: type, gpa: std.mem.Allocator) Error!T {
    const array = @typeInfo(T).array;
    var value: T = undefined;
    if (comptime scalarLayout(array.child) != null) {
        try dec.readScalarElements(array.child, value[0..]);
    } else {
        var initialized: usize = 0;
        errdefer for (value[0..initialized]) |*item| freeDecoded(array.child, item, gpa);
        for (&value) |*item| {
            item.* = if (@typeInfo(array.child) == .array) try decodeArrayElements(dec, array.child, gpa) else try decodeAlloc(dec, array.child, gpa);
            initialized += 1;
        }
    }
    return value;
}

fn minimumElementSize(comptime T: type, comptime version: Version, comptime profile: CollectionProfile, comptime depth: usize) usize {
    if (depth > 64) return 0;
    if (T == Str) return 5;
    if (T == WChar) return 2;
    if (T == WStr) return 4;
    return switch (@typeInfo(T)) {
        .bool => 1,
        .int, .float, .@"enum" => @sizeOf(T),
        .pointer => |p| if (p.size == .slice) 4 + (if (version == .v2 and !elementIsPrimitive(p.child, profile)) @as(usize, 4) else 0) else 0,
        .optional => |o| minimumElementSize(o.child, version, profile, depth + 1),
        .array => |a| a.len * minimumElementSize(a.child, version, profile, depth + 1) + (if (version == .v2 and arrayHasDelimiter(T, profile)) @as(usize, 4) else 0),
        .@"struct" => |info| blk: {
            if (stringBound(T) != null) break :blk if (isWideStringWrapper(T)) 4 else 5;
            if (@hasDecl(T, "xtypes_sequence")) break :blk 4 + (if (version == .v2 and !elementIsPrimitive(T.xtypes_sequence.element, profile)) @as(usize, 4) else 0);
            if (@hasDecl(T, "xtypes_map")) break :blk 4 + (if (version == .v2 and mapHasDelimiter(T.xtypes_map.key, T.xtypes_map.value, profile)) @as(usize, 4) else 0);
            if (@hasDecl(T, "xtypes_mutable_inner")) break :blk if (version == .v2) 4 else minimumElementSize(T.xtypes_mutable_inner, version, profile, depth + 1);
            if (@hasDecl(T, "xtypes_extensible_inner")) break :blk (if (version == .v2) @as(usize, 4) else 0) + minimumElementSize(T.xtypes_extensible_inner, version, profile, depth + 1);
            if (@hasDecl(T, "xtypes_alias_target")) break :blk minimumElementSize(T.xtypes_alias_target, version, profile, depth + 1);
            if (info.layout == .@"packed") break :blk @sizeOf(T);
            var size: usize = 0;
            for (info.fields) |field| {
                if (field.is_comptime or isNonSerialized(T, field.name)) continue;
                size += if (version == .v2 and @typeInfo(field.type) == .optional) 1 else minimumElementSize(field.type, version, profile, depth + 1);
            }
            break :blk size;
        },
        else => 0,
    };
}

fn decodeSequenceAlloc(dec: *Decoder, comptime Element: type, bound: u32, gpa: std.mem.Allocator) Error![]Element {
    const frame = try framing.Frame.enter(dec, dec.version == .v2 and !elementIsPrimitive(Element, dec.collection_profile));
    defer frame.restore(dec);
    const len = try dec.readU32();
    if (bound != 0 and len > bound) return error.Overflow;
    const minimum = if (dec.version == .v2)
        (if (dec.collection_profile == .standard) comptime minimumElementSize(Element, .v2, .standard, 0) else comptime minimumElementSize(Element, .v2, .fast_cdr_2, 0))
    else
        comptime minimumElementSize(Element, .v1, .standard, 0);
    if (minimum != 0 and len > dec.remaining() / minimum) return error.EndOfBuffer;
    const items = try gpa.alloc(Element, len);
    var initialized: usize = 0;
    errdefer {
        for (items[0..initialized]) |*item| freeDecoded(Element, item, gpa);
        gpa.free(items);
    }
    if (comptime scalarLayout(Element) != null) {
        try dec.readScalarElements(Element, items);
        initialized = len;
    } else if (minimum == 0 and comptime @sizeOf(Element) == 0) {
        // Valid zero-sized aggregates consume no bytes per element.
        initialized = len;
    } else {
        for (items) |*item| {
            item.* = try decodeAlloc(dec, Element, gpa);
            initialized += 1;
        }
    }
    try frame.finish(dec);
    return items;
}

/// Decode an XCDR2 mutable struct body with owned sequences.
fn decodeMutableAlloc(dec: *Decoder, comptime Inner: type, gpa: std.mem.Allocator) Error!Inner {
    const info = @typeInfo(Inner);
    if (info != .@"struct") @compileError("mutable wrapper requires a struct");
    const frame = try framing.Frame.enter(dec, true);
    defer frame.restore(dec);
    var value: Inner = defaultValue(Inner);
    var initialized = [_]bool{false} ** info.@"struct".fields.len;
    errdefer inline for (info.@"struct".fields, 0..) |field, index| {
        if (!field.is_comptime and initialized[index]) freeDecoded(field.type, &@field(value, field.name), gpa);
    };
    while (dec.pos < dec.data.len) {
        const member = try framing.Member.enter(dec);
        defer member.frame.restore(dec);
        var known = false;
        inline for (info.@"struct".fields, 0..) |field, index| {
            if (!field.is_comptime and !isNonSerialized(Inner, field.name) and memberId(Inner, index) == member.id) {
                if (initialized[index]) return error.InvalidSubmessage;
                @field(value, field.name) = try decodeAlloc(dec, field.type, gpa);
                initialized[index] = true;
                known = true;
                try member.frame.finish(dec);
            }
        }
        if (!known and member.must_understand) return error.UnknownMustUnderstandMember;
        member.skip(dec);
    }
    try frame.finish(dec);
    // Members absent from the payload take their declared defaults; clone
    // them so `freeDecoded` owns every string and sequence in the result.
    try materializeDefaultAlloc(Inner, &value, &initialized, gpa);
    return value;
}

/// Decode an XCDR2 appendable struct body with owned sequences. Trailing
/// members the writer did not serialize keep their IDL `@default` values.
fn decodeExtensibleAlloc(dec: *Decoder, comptime Inner: type, gpa: std.mem.Allocator) Error!Inner {
    const info = @typeInfo(Inner);
    if (info != .@"struct") @compileError("appendable wrapper requires a struct");
    const body_len = try dec.readU32();
    const body_end = dec.pos + body_len;
    if (body_end > dec.data.len) return error.EndOfBuffer;
    var value: Inner = defaultValue(Inner);
    var present = [_]bool{false} ** info.@"struct".fields.len;
    errdefer inline for (info.@"struct".fields, 0..) |field, index| {
        if (!field.is_comptime and present[index]) freeDecoded(field.type, &@field(value, field.name), gpa);
    };
    var active = true;
    inline for (info.@"struct".fields, 0..) |field, index| {
        if (field.is_comptime) continue;
        if (comptime isNonSerialized(Inner, field.name)) continue;
        if (active) {
            if (dec.pos >= body_end) {
                active = false;
            } else {
                if (@typeInfo(field.type) == .optional) {
                    const has_value = try dec.readBool();
                    @field(value, field.name) = if (has_value)
                        try decodeAlloc(dec, @typeInfo(field.type).optional.child, gpa)
                    else
                        null;
                } else {
                    @field(value, field.name) = try decodeAlloc(dec, field.type, gpa);
                }
                present[index] = true;
                if (dec.pos > body_end) return error.EndOfBuffer;
            }
        }
    }
    dec.pos = body_end;
    try materializeDefaultAlloc(Inner, &value, &present, gpa);
    return value;
}

/// Replace static `@default` values for members that the writer did not send
/// with heap-owned copies, so `freeDecoded` can release the result.
fn materializeDefaultAlloc(
    comptime Inner: type,
    value: *Inner,
    present: []const bool,
    gpa: std.mem.Allocator,
) Error!void {
    if (!@hasDecl(Inner, "xtypes_member_defaults")) return;
    const defaults = Inner.xtypes_member_defaults;
    const info = @typeInfo(@TypeOf(defaults));
    inline for (info.@"struct".fields) |default_field| {
        if (comptime fieldIndex(Inner, default_field.name)) |index| {
            if (!present[index]) {
                @field(value.*, default_field.name) = try cloneDecoded(
                    default_field.type,
                    @field(defaults, default_field.name),
                    gpa,
                );
            }
        }
    }
}

fn fieldIndex(comptime T: type, comptime name: []const u8) ?usize {
    inline for (@typeInfo(T).@"struct".fields, 0..) |field, index| {
        if (std.mem.eql(u8, field.name, name)) return index;
    }
    return null;
}

/// Initial value for a generated type: IDL `@default` values where declared,
/// zeroes elsewhere. The XCDR2 decoders start from it so members the writer
/// did not serialize take their declared default.
pub fn defaultValue(comptime T: type) T {
    const info = @typeInfo(T);
    if (info == .@"struct") {
        if (@hasDecl(T, "xtypesDefaultValue")) return T.xtypesDefaultValue();
        if (@hasDecl(T, "xtypes_extensible_inner")) return .{ .value = defaultValue(T.xtypes_extensible_inner) };
        if (@hasDecl(T, "xtypes_mutable_inner")) return .{ .value = defaultValue(T.xtypes_mutable_inner) };
    }
    return std.mem.zeroes(T);
}

/// Deep-copy a value built from static data (IDL defaults) into `gpa` so the
/// result can be released with `freeDecoded`.
pub fn cloneDecoded(comptime T: type, value: T, gpa: std.mem.Allocator) Error!T {
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice) return value;
            const out = try gpa.alloc(p.child, value.len);
            var initialized: usize = 0;
            errdefer {
                for (out[0..initialized]) |*item| freeDecoded(p.child, item, gpa);
                gpa.free(out);
            }
            while (initialized < value.len) : (initialized += 1) {
                out[initialized] = try cloneDecoded(p.child, value[initialized], gpa);
            }
            return out;
        },
        .optional => |o| {
            if (value) |inner| return try cloneDecoded(o.child, inner, gpa);
            return null;
        },
        .array => |a| {
            var out: [a.len]a.child = undefined;
            for (value, 0..) |item, index| out[index] = try cloneDecoded(a.child, item, gpa);
            return out;
        },
        .@"struct" => |s| {
            if (T == Str) return .{ .value = try gpa.dupe(u8, value.value) };
            if (T == WStr) return .{ .value = try gpa.dupe(u16, value.value) };
            if (comptime stringBound(T) != null) {
                if (comptime isWideStringWrapper(T)) return .{ .value = try gpa.dupe(u16, value.value) };
                return .{ .value = try gpa.dupe(u8, value.value) };
            }
            if (T == WChar) return value;
            if (@hasDecl(T, "xtypes_union")) {
                var out = value;
                switch (value.payload) {
                    inline else => |payload, tag| {
                        @field(out.payload, @tagName(tag)) = try cloneDecoded(@TypeOf(payload), payload, gpa);
                    },
                }
                return out;
            }
            if (@hasDecl(T, "xtypes_map")) {
                const map_info = T.xtypes_map;
                const entries = try gpa.alloc(T.Entry, value.entries.len);
                var initialized: usize = 0;
                errdefer {
                    for (entries[0..initialized]) |*entry| {
                        freeDecoded(map_info.key, &entry.key, gpa);
                        freeDecoded(map_info.value, &entry.value, gpa);
                    }
                    gpa.free(entries);
                }
                while (initialized < value.entries.len) : (initialized += 1) {
                    const source = value.entries[initialized];
                    const key = try cloneDecoded(map_info.key, source.key, gpa);
                    errdefer freeDecoded(map_info.key, &key, gpa);
                    const entry_value = try cloneDecoded(map_info.value, source.value, gpa);
                    entries[initialized] = .{ .key = key, .value = entry_value };
                }
                return .{ .entries = entries };
            }
            if (@hasDecl(T, "xtypes_sequence")) {
                const sequence = T.xtypes_sequence;
                const items = try gpa.alloc(sequence.element, value.items.len);
                var initialized: usize = 0;
                errdefer {
                    for (items[0..initialized]) |*item| freeDecoded(sequence.element, item, gpa);
                    gpa.free(items);
                }
                while (initialized < value.items.len) : (initialized += 1) {
                    items[initialized] = try cloneDecoded(sequence.element, value.items[initialized], gpa);
                }
                return .{ .items = items };
            }
            if (@hasDecl(T, "xtypes_enum_inner")) return value;
            if (@hasDecl(T, "xtypes_bitset_fields")) return value;
            if (s.layout == .@"packed") return value;
            var out = value;
            inline for (s.fields) |field| {
                if (!field.is_comptime) {
                    @field(out, field.name) = try cloneDecoded(field.type, @field(value, field.name), gpa);
                }
            }
            return out;
        },
        .@"union" => {
            switch (value) {
                inline else => |payload, tag| {
                    return @unionInit(T, @tagName(tag), try cloneDecoded(@TypeOf(payload), payload, gpa));
                },
            }
        },
        else => return value,
    }
}

/// Free a value previously produced by `decodeAlloc`.
pub fn freeDecoded(comptime T: type, value: *const T, gpa: std.mem.Allocator) void {
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice) return;
            if (p.child != u8) {
                for (value.*) |*item| freeDecoded(p.child, item, gpa);
            }
            gpa.free(value.*);
        },
        .optional => |o| {
            if (value.*) |inner| {
                var copy = inner;
                freeDecoded(o.child, &copy, gpa);
            }
        },
        .@"struct" => |s| {
            if (T == Str or T == WStr) {
                gpa.free(value.value);
                return;
            }
            if (comptime stringBound(T) != null) {
                gpa.free(value.value);
                return;
            }
            if (T == WChar) return;
            if (@hasDecl(T, "xtypes_union")) {
                switch (value.payload) {
                    inline else => |payload| {
                        var copy = payload;
                        freeDecoded(@TypeOf(payload), &copy, gpa);
                    },
                }
                return;
            }
            if (@hasDecl(T, "xtypes_map")) {
                const map_info = T.xtypes_map;
                for (value.entries) |*entry| {
                    freeDecoded(map_info.key, &entry.key, gpa);
                    freeDecoded(map_info.value, &entry.value, gpa);
                }
                gpa.free(value.entries);
                return;
            }
            if (s.layout == .@"packed") return;
            inline for (s.fields) |f| {
                if (!f.is_comptime) freeDecoded(f.type, &@field(value.*, f.name), gpa);
            }
        },
        .array => |a| {
            if (a.child != u8) {
                for (value) |*item| freeDecoded(a.child, item, gpa);
            }
        },
        .@"union" => {
            switch (value.*) {
                inline else => |payload| freeDecoded(@TypeOf(payload), &payload, gpa),
            }
        },
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "CDR tagged union round trip" {
    const Tag = enum(u32) { num, text };
    const U = union(Tag) {
        num: u32,
        text: Str,
    };
    const gpa = testing.allocator;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var enc = Encoder.init(gpa, &buf, .little);
    try enc.write(U{ .num = 0x11223344 });
    // Discriminator (u32 enum), then the selected member.
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0x44, 0x33, 0x22, 0x11 }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    const num = try dec.read(U);
    try testing.expectEqual(@as(u32, 0x11223344), num.num);

    buf.clearRetainingCapacity();
    enc = Encoder.init(gpa, &buf, .little);
    try enc.write(U{ .text = .{ .value = "hi" } });
    var dec2 = Decoder.init(buf.items, .little);
    const text = try decodeAlloc(&dec2, U, gpa);
    defer freeDecoded(U, &text, gpa);
    try testing.expectEqualStrings("hi", text.text.value);
}

test "CDR integer and float alignment" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.writeU8(0x11);
    try enc.writeU32(0x22334455);
    try enc.writeU64(0x0102030405060708);
    try enc.writeF32(1.5);
    try testing.expectEqualSlices(u8, &.{
        0x11, 0,    0,    0,    0x55, 0x44, 0x33, 0x22,
        0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
        0x00, 0x00, 0xc0, 0x3f,
    }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    try testing.expectEqual(@as(u8, 0x11), try dec.readU8());
    try testing.expectEqual(@as(u32, 0x22334455), try dec.readU32());
    try testing.expectEqual(@as(u64, 0x0102030405060708), try dec.readU64());
    try testing.expectEqual(@as(f32, 1.5), try dec.readF32());
}

test "CDR big endian" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .big);
    try enc.writeU16(0x1234);
    try enc.writeI32(-2);
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x00, 0x00, 0xff, 0xff, 0xff, 0xfe }, buf.items);

    var dec = Decoder.init(buf.items, .big);
    try testing.expectEqual(@as(u16, 0x1234), try dec.readU16());
    try testing.expectEqual(@as(i32, -2), try dec.readI32());
}

test "CDR string and sequence" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.write(Str{ .value = "hello" });
    const numbers = [_]u16{ 1, 2, 3 };
    const octets = [_]u8{ 9, 8, 7 };
    try enc.write(@as([]const u16, &numbers));
    try enc.write(@as([]const u8, &octets));

    var dec = Decoder.init(buf.items, .little);
    const s = try dec.read(Str);
    try testing.expectEqualStrings("hello", s.value);
    const seq = try dec.readAlloc([]u16, testing.allocator);
    defer testing.allocator.free(seq);
    try testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, seq);
    const bytes = try dec.readAlloc([]u8, testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{ 9, 8, 7 }, bytes);
}

test "CDR wchar and wstring layout" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.write(WChar{ .value = 0x0041 });
    try enc.write(WStr{ .value = &.{ 0x0048, 0x0069 } });
    try testing.expectEqualSlices(u8, &.{
        0x41, 0x00, // wchar 'A', 2-byte aligned
        0x00, 0x00, // pad to the 4-byte wstring length
        0x03, 0x00, 0x00, 0x00, // 2 code units + NUL
        0x48, 0x00, 0x69, 0x00,
        0x00, 0x00,
    }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    try testing.expectEqual(@as(u16, 0x0041), (try dec.read(WChar)).value);
    const text = try dec.readAlloc(WStr, testing.allocator);
    defer testing.allocator.free(text.value);
    try testing.expectEqualSlices(u16, &.{ 0x0048, 0x0069 }, text.value);
}

test "CDR wstring big endian and empty string" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .big);
    try enc.write(WStr{ .value = &.{} });
    try enc.write(WStr{ .value = &.{0x4F60} });
    try testing.expectEqualSlices(u8, &.{
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, // empty: one NUL code unit
        0x00, 0x00, // pad to the next 4-byte length
        0x00, 0x00,
        0x00, 0x02,
        0x4F, 0x60,
        0x00, 0x00,
    }, buf.items);

    var dec = Decoder.init(buf.items, .big);
    const empty = try dec.readAlloc(WStr, testing.allocator);
    defer testing.allocator.free(empty.value);
    try testing.expectEqual(@as(usize, 0), empty.value.len);
    const one = try dec.readAlloc(WStr, testing.allocator);
    defer testing.allocator.free(one.value);
    try testing.expectEqualSlices(u16, &.{0x4F60}, one.value);
}

test "CDR wstring accepts a missing terminator and rejects truncation" {
    // Fast-CDR 2.x writes the code-unit count without a trailing NUL.
    const without_nul = [_]u8{
        0x02, 0x00, 0x00, 0x00,
        0x48, 0x00, 0x69, 0x00,
    };
    var dec = Decoder.init(&without_nul, .little);
    const text = try dec.readAlloc(WStr, testing.allocator);
    defer testing.allocator.free(text.value);
    try testing.expectEqualSlices(u16, &.{ 0x0048, 0x0069 }, text.value);

    const truncated = [_]u8{
        0x03, 0x00, 0x00, 0x00,
        0x48, 0x00,
    };
    var bad = Decoder.init(&truncated, .little);
    try testing.expectError(error.EndOfBuffer, bad.readAlloc(WStr, testing.allocator));
}

test "CDR struct round trip" {
    const Inner = struct { x: i16, y: [3]u8 };
    const Sample = struct {
        id: u64,
        flag: bool,
        name: Str,
        inner: Inner,
        values: [2]f64,
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    const original = Sample{
        .id = 0xdeadbeefcafebabe,
        .flag = true,
        .name = .{ .value = "sample" },
        .inner = .{ .x = -7, .y = .{ 1, 2, 3 } },
        .values = .{ 0.25, -9.5 },
    };
    try enc.write(original);

    var dec = Decoder.init(buf.items, .little);
    const decoded = try dec.read(Sample);
    try testing.expectEqual(original.id, decoded.id);
    try testing.expectEqual(original.flag, decoded.flag);
    try testing.expectEqualStrings("sample", decoded.name.value);
    try testing.expectEqual(original.inner.x, decoded.inner.x);
    try testing.expectEqualSlices(u8, &original.inner.y, &decoded.inner.y);
    try testing.expectEqualSlices(f64, &original.values, &decoded.values);
}

test "CDR encapsulation header" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = try beginEncapsulated(testing.allocator, &buf, .cdr_le);
    try enc.writeU32(0x11223344);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x01, 0x00, 0x00, 0x44, 0x33, 0x22, 0x11 }, buf.items);
    const hdr = try parseEncapsulation(buf.items);
    try testing.expectEqual(RepresentationIdentifier.cdr_le, hdr.representation);
    var dec = Decoder.init(buf.items[ENCAPSULATION_SIZE..], .little);
    try testing.expectEqual(@as(u32, 0x11223344), try dec.readU32());
}

test "CDR rejects truncated and invalid data" {
    var dec = Decoder.init(&.{ 1, 2 }, .little);
    try testing.expectError(error.EndOfBuffer, dec.readU32());

    var bad_bool = Decoder.init(&.{2}, .little);
    try testing.expectError(error.InvalidBoolean, bad_bool.readBool());

    var bad_str = Decoder.init(&.{ 3, 0, 0, 0, 'a', 'b', 'c' }, .little);
    try testing.expectError(error.InvalidString, bad_str.readString());
}

test "CDR sequence decodeAlloc and free" {
    const Sample = struct {
        name: Str,
        values: []const u16,
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.write(Sample{ .name = .{ .value = "seq" }, .values = &.{ 4, 5, 6 } });

    var dec = Decoder.init(buf.items, .little);
    var decoded = try decodeAlloc(&dec, Sample, testing.allocator);
    defer freeDecoded(Sample, &decoded, testing.allocator);
    try testing.expectEqualStrings("seq", decoded.name.value);
    try testing.expectEqualSlices(u16, &.{ 4, 5, 6 }, decoded.values);
}

test "fuzz: random CDR streams do not panic" {
    const Sample = struct {
        id: u64,
        name: Str,
        values: [4]u16,
        flag: bool,
    };
    var prng = std.Random.DefaultPrng.init(0x9e3779b9);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    var iter: usize = 0;
    while (iter < 5000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        const endian: Endian = if ((len & 1) == 0) .little else .big;
        var dec = Decoder.init(buf[0..len], endian);
        _ = dec.read(Sample) catch {};
        var dec2 = Decoder.init(buf[0..len], .little);
        _ = dec2.readString() catch {};
        _ = dec2.readU32() catch {};
        _ = dec2.readF64() catch {};
    }
}

test "XCDR2 caps 8-byte alignment at 4" {
    const Sample = struct {
        tag: u8,
        value: u64,
        name: Str,
    };
    var v1_buf: std.ArrayList(u8) = .empty;
    defer v1_buf.deinit(std.testing.allocator);
    var v1 = try beginEncapsulated(std.testing.allocator, &v1_buf, .cdr_le);
    try v1.write(Sample{ .tag = 1, .value = 0x1122334455667788, .name = .{ .value = "x" } });
    // header + tag + 7 pad + 8 value + 4 len + 2 bytes
    try std.testing.expectEqual(@as(usize, 4 + 1 + 7 + 8 + 4 + 2), v1_buf.items.len);

    var v2_buf: std.ArrayList(u8) = .empty;
    defer v2_buf.deinit(std.testing.allocator);
    var v2 = try beginEncapsulated(std.testing.allocator, &v2_buf, .cdr2_le);
    try v2.write(Sample{ .tag = 1, .value = 0x1122334455667788, .name = .{ .value = "x" } });
    // header + tag + 3 pad + 8 value + 4 len + 2 bytes
    try std.testing.expectEqual(@as(usize, 4 + 1 + 3 + 8 + 4 + 2), v2_buf.items.len);

    const hdr = try parseEncapsulation(v2_buf.items);
    try std.testing.expectEqual(Version.v2, hdr.representation.version());
    var dec = Decoder.initWithVersion(v2_buf.items[ENCAPSULATION_SIZE..], .little, .v2);
    const parsed = try dec.read(Sample);
    try std.testing.expectEqual(@as(u8, 1), parsed.tag);
    try std.testing.expectEqual(@as(u64, 0x1122334455667788), parsed.value);
    try std.testing.expectEqualStrings("x", parsed.name.value);
}

test "XCDR2 mutable headers round trip" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.writeDHeader(0x24);
    try enc.writeEMHeader(.{ .member_id = 0x1001, .length_code = .next_int, .length = 40 });
    try enc.writeEMHeader(.{ .member_id = 5, .must_understand = true, .length_code = .four });
    try testing.expectEqualSlices(u8, &.{
        0x24, 0x00, 0x00, 0x00,
        0x01, 0x10, 0x00, 0x40,
        0x28, 0x00, 0x00, 0x00,
        0x05, 0x00, 0x00, 0xa0,
    }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    try testing.expectEqual(@as(u32, 0x24), try dec.readU32());
    const first = try dec.readEMHeader();
    try testing.expectEqual(@as(u32, 0x1001), first.member_id);
    try testing.expect(!first.must_understand);
    try testing.expectEqual(LengthCode.next_int, first.length_code);
    try testing.expectEqual(@as(u32, 40), first.length);
    const second = try dec.readEMHeader();
    try testing.expectEqual(@as(u32, 5), second.member_id);
    try testing.expect(second.must_understand);
    try testing.expectEqual(LengthCode.four, second.length_code);
}

test "XCDR2 mutable header rejects truncation" {
    var dec = Decoder.init(&.{ 0x01, 0x10, 0x00, 0x40 }, .little);
    try testing.expectError(error.EndOfBuffer, dec.readEMHeader());
}

test "XCDR2 mutable must-understand unknown member is rejected" {
    const Inner = struct { a: u32 };
    const Wrapper = struct {
        pub const xtypes_mutable_inner = Inner;
        value: Inner,
    };
    // DHEADER 16, member 0 (u32, LC=2), unknown member 7 (LC=0, 1 byte).
    const must_understand = [_]u8{
        0x10, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x20,
        0x44, 0x33, 0x22, 0x11,
        0x07, 0x00, 0x00, 0x80,
        0xaa, 0x00, 0x00, 0x00,
    };
    var dec = Decoder.initWithVersion(&must_understand, .little, .v2);
    try testing.expectError(error.UnknownMustUnderstandMember, dec.read(Wrapper));

    const optional = [_]u8{
        0x10, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x20,
        0x44, 0x33, 0x22, 0x11,
        0x07, 0x00, 0x00, 0x00,
        0xaa, 0x00, 0x00, 0x00,
    };
    var dec2 = Decoder.initWithVersion(&optional, .little, .v2);
    const parsed = try dec2.read(Wrapper);
    try testing.expectEqual(@as(u32, 0x11223344), parsed.value.a);
}

test "CDR bitmask packed struct round trip" {
    const Flags = packed struct(u16) {
        read: bool,
        write: bool,
        exec: bool,
        _reserved: u13,
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.write(Flags{ .read = true, .write = false, .exec = true, ._reserved = 0 });
    try testing.expectEqualSlices(u8, &.{ 0x05, 0x00 }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    const flags = try dec.read(Flags);
    try testing.expect(flags.read);
    try testing.expect(!flags.write);
    try testing.expect(flags.exec);
}

test "CDR bitset holder-type layout matches fastddsgen" {
    // fastddsgen 2.1.4 for:
    //   bitset MyBitset { bitfield<3> a; bitfield<1> b; bitfield<4>;
    //                     bitfield<10> c; bitfield<12, short> d, e, f; };
    // It serializes each named bitfield as its holder type with normal
    // alignment; unnamed bitfields are skipped.
    const MyBitset = struct {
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
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.write(MyBitset{ .a = 5, .b = true, .c = 333, .d = 0x0ABC, .e = 1, .f = 0 });
    try testing.expectEqualSlices(u8, &.{ 0x05, 0x01, 0x4d, 0x01, 0xbc, 0x0a, 0x01, 0x00, 0x00, 0x00 }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    const value = try dec.read(MyBitset);
    try testing.expectEqual(@as(i8, 5), value.a);
    try testing.expect(value.b);
    try testing.expectEqual(@as(u16, 333), value.c);
    try testing.expectEqual(@as(i16, 0x0ABC), value.d);
    try testing.expectEqual(@as(i16, 1), value.e);
    try testing.expectEqual(@as(i16, 0), value.f);
}

test "CDR bitset masks values to the declared width" {
    const Small = struct {
        a: i8,
        d: i16,
        pub const xtypes_bitset_fields = .{
            .{ .name = "a", .bits = 3 },
            .{ .name = "d", .bits = 12 },
        };
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.write(Small{ .a = -1, .d = -1 });
    try testing.expectEqualSlices(u8, &.{ 0x07, 0x00, 0xff, 0x0f }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    const value = try dec.read(Small);
    try testing.expectEqual(@as(i8, 7), value.a);
    try testing.expectEqual(@as(i16, 0x0FFF), value.d);
}

test "CDR map round trip" {
    const AttrMap = struct {
        pub const Entry = struct { key: Str, value: u32 };
        pub const xtypes_map = .{ .key = Str, .value = u32, .bound = 0 };
        entries: []Entry,
    };
    const Sample = struct { id: u32, attrs: AttrMap };
    const gpa = testing.allocator;

    var entries = [_]AttrMap.Entry{
        .{ .key = .{ .value = "alpha" }, .value = 1 },
        .{ .key = .{ .value = "beta" }, .value = 2 },
    };
    const value = Sample{ .id = 7, .attrs = .{ .entries = &entries } };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var enc = Encoder.init(gpa, &buf, .little);
    try enc.write(value);
    try testing.expectEqualSlices(u8, &.{
        7, 0, 0, 0, // id
        2, 0, 0, 0, // entry count
        6, 0, 0, 0, 'a', 'l', 'p', 'h', 'a', 0, 0, 0, // "alpha" + pad
        1, 0, 0, 0, // value 1
        5, 0, 0, 0, 'b', 'e', 't', 'a', 0, 0, 0, 0, // "beta" + pad
        2, 0, 0, 0, // value 2
    }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    const decoded = try decodeAlloc(&dec, Sample, gpa);
    defer freeDecoded(Sample, &decoded, gpa);
    try testing.expectEqual(@as(u32, 7), decoded.id);
    try testing.expectEqual(@as(usize, 2), decoded.attrs.entries.len);
    try testing.expectEqualStrings("alpha", decoded.attrs.entries[0].key.value);
    try testing.expectEqual(@as(u32, 1), decoded.attrs.entries[0].value);
    try testing.expectEqualStrings("beta", decoded.attrs.entries[1].key.value);
    try testing.expectEqual(@as(u32, 2), decoded.attrs.entries[1].value);
}

test "CDR appendable delimiter header" {
    const Inner = struct { id: u32, value: u32 };
    const App = struct {
        pub const xtypes_extensible_inner = Inner;
        pub const xtypes_extensible_name: ?[]const u8 = null;
        value: Inner,
    };
    const gpa = testing.allocator;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var enc = Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(App{ .value = .{ .id = 1, .value = 2 } });
    try testing.expectEqualSlices(u8, &.{ 0x08, 0, 0, 0, 0x01, 0, 0, 0, 0x02, 0, 0, 0 }, buf.items);

    var dec = Decoder.initWithVersion(buf.items, .little, .v2);
    const app = try dec.read(App);
    try testing.expectEqual(@as(u32, 1), app.value.id);
    try testing.expectEqual(@as(u32, 2), app.value.value);

    buf.clearRetainingCapacity();
    enc = Encoder.initWithVersion(gpa, &buf, .little, .v1);
    try enc.write(App{ .value = .{ .id = 3, .value = 4 } });
    try testing.expectEqualSlices(u8, &.{ 0x03, 0, 0, 0, 0x04, 0, 0, 0 }, buf.items);
    var dec1 = Decoder.initWithVersion(buf.items, .little, .v1);
    const app1 = try dec1.read(App);
    try testing.expectEqual(@as(u32, 3), app1.value.id);
}

test "CDR mutable struct round trip" {
    const Inner = struct { id: u32, value: u32 };
    const Mut = struct {
        pub const xtypes_mutable_inner = Inner;
        pub const xtypes_mutable_name: ?[]const u8 = null;
        value: Inner,
    };
    const gpa = testing.allocator;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var enc = Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(Mut{ .value = .{ .id = 1, .value = 2 } });
    try testing.expectEqualSlices(u8, &.{
        0x10, 0, 0, 0, // DHEADER
        0x00, 0, 0, 0x20, 0x01, 0, 0, 0, // member 0, LC 2
        0x01, 0, 0, 0x20, 0x02, 0, 0, 0, // member 1, LC 2
    }, buf.items);

    var dec = Decoder.initWithVersion(buf.items, .little, .v2);
    const value = try dec.read(Mut);
    try testing.expectEqual(@as(u32, 1), value.value.id);
    try testing.expectEqual(@as(u32, 2), value.value.value);

    buf.clearRetainingCapacity();
    enc = Encoder.initWithVersion(gpa, &buf, .little, .v1);
    try enc.write(Mut{ .value = .{ .id = 3, .value = 4 } });
    try testing.expectEqualSlices(u8, &.{ 0x03, 0, 0, 0, 0x04, 0, 0, 0 }, buf.items);
}

test "CDR decodes a CycloneDDS mutable payload" {
    const FinalInner = struct { a: u32 };
    const RichInner = struct {
        id: u32,
        text: Str,
        inner: FinalInner,
        big: u64,
    };
    const Rich = struct {
        pub const xtypes_mutable_inner = RichInner;
        pub const xtypes_mutable_name: ?[]const u8 = null;
        value: RichInner,
    };
    const gpa = testing.allocator;
    // CycloneDDS 0.10.5 XCDR2 PL_CDR2 payload for
    //   @mutable struct { unsigned long id; string text; Inner inner;
    //                     unsigned long long big; }
    // with id=10, text="hi", inner.a=7, big=0x1122334455667788.
    const payload = [_]u8{
        0x00, 0x0b, 0x00, 0x00,
        0x2c, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x20,
        0x0a, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x50,
        0x03, 0x00, 0x00, 0x00,
        0x68, 0x69, 0x00, 0x00,
        0x02, 0x00, 0x00, 0x40,
        0x04, 0x00, 0x00, 0x00,
        0x07, 0x00, 0x00, 0x00,
        0x03, 0x00, 0x00, 0x30,
        0x88, 0x77, 0x66, 0x55,
        0x44, 0x33, 0x22, 0x11,
    };
    var dec = Decoder.initWithVersion(payload[ENCAPSULATION_SIZE..], .little, .v2);
    const value = try decodeAlloc(&dec, Rich, gpa);
    defer freeDecoded(Rich, &value, gpa);
    try testing.expectEqual(@as(u32, 10), value.value.id);
    try testing.expectEqualStrings("hi", value.value.text.value);
    try testing.expectEqual(@as(u32, 7), value.value.inner.a);
    try testing.expectEqual(@as(u64, 0x1122334455667788), value.value.big);
}

test "CDR optional members in XCDR2 and XCDR1" {
    const Sample = struct { maybe: ?u32, always: u32 };
    const gpa = testing.allocator;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var enc = Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(Sample{ .maybe = 42, .always = 7 });
    try testing.expectEqualSlices(u8, &.{ 0x01, 0, 0, 0, 0x2a, 0, 0, 0, 0x07, 0, 0, 0 }, buf.items);

    buf.clearRetainingCapacity();
    enc = Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(Sample{ .maybe = null, .always = 7 });
    try testing.expectEqualSlices(u8, &.{ 0x00, 0, 0, 0, 0x07, 0, 0, 0 }, buf.items);

    // CycloneDDS XCDR2 payloads for the same two values (encapsulation
    // stripped).
    var dec = Decoder.initWithVersion(&.{ 0x01, 0, 0, 0, 0x2a, 0, 0, 0, 0x07, 0, 0, 0 }, .little, .v2);
    const present = try dec.read(Sample);
    try testing.expectEqual(@as(?u32, 42), present.maybe);
    try testing.expectEqual(@as(u32, 7), present.always);

    var dec2 = Decoder.initWithVersion(&.{ 0x00, 0, 0, 0, 0x07, 0, 0, 0 }, .little, .v2);
    const absent = try dec2.read(Sample);
    try testing.expectEqual(@as(?u32, null), absent.maybe);
    try testing.expectEqual(@as(u32, 7), absent.always);

    // XCDR1 cannot represent absence: present members use the plain layout.
    buf.clearRetainingCapacity();
    enc = Encoder.initWithVersion(gpa, &buf, .little, .v1);
    try enc.write(Sample{ .maybe = 5, .always = 6 });
    try testing.expectEqualSlices(u8, &.{ 0x05, 0, 0, 0, 0x06, 0, 0, 0 }, buf.items);
    var dec3 = Decoder.initWithVersion(buf.items, .little, .v1);
    const v1 = try dec3.read(Sample);
    try testing.expectEqual(@as(?u32, 5), v1.maybe);
}

test "CDR mutable optional members" {
    const Inner = struct { maybe: ?u32, always: u32 };
    const Mut = struct {
        pub const xtypes_mutable_inner = Inner;
        pub const xtypes_mutable_name: ?[]const u8 = null;
        value: Inner,
    };
    const gpa = testing.allocator;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var enc = Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(Mut{ .value = .{ .maybe = 42, .always = 7 } });
    try testing.expectEqualSlices(u8, &.{
        0x10, 0, 0, 0,
        0x00, 0, 0, 0x20,
        0x2a, 0, 0, 0,
        0x01, 0, 0, 0x20,
        0x07, 0, 0, 0,
    }, buf.items);

    buf.clearRetainingCapacity();
    enc = Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(Mut{ .value = .{ .maybe = null, .always = 7 } });
    try testing.expectEqualSlices(u8, &.{
        0x08, 0, 0, 0,
        0x01, 0, 0, 0x20,
        0x07, 0, 0, 0,
    }, buf.items);

    // CycloneDDS payloads (encapsulation stripped): absent member 0 is
    // omitted entirely.
    var dec = Decoder.initWithVersion(&.{
        0x10, 0, 0, 0,
        0x00, 0, 0, 0x20,
        0x2a, 0, 0, 0,
        0x01, 0, 0, 0x20,
        0x07, 0, 0, 0,
    }, .little, .v2);
    const present = try dec.read(Mut);
    try testing.expectEqual(@as(?u32, 42), present.value.maybe);
    try testing.expectEqual(@as(u32, 7), present.value.always);

    var dec2 = Decoder.initWithVersion(&.{
        0x08, 0, 0, 0,
        0x01, 0, 0, 0x20,
        0x07, 0, 0, 0,
    }, .little, .v2);
    const absent = try dec2.read(Mut);
    try testing.expectEqual(@as(?u32, null), absent.value.maybe);
    try testing.expectEqual(@as(u32, 7), absent.value.always);
}

test "CDR mutable wide character members round trip" {
    const Inner = struct { code: WChar, text: WStr };
    const Mut = struct {
        pub const xtypes_mutable_inner = Inner;
        pub const xtypes_mutable_name: ?[]const u8 = null;
        value: Inner,
    };
    const gpa = testing.allocator;
    const text = [_]u16{ 0x4F60, 0x597D };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var enc = Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(Mut{ .value = .{ .code = .{ .value = 0x0041 }, .text = .{ .value = &text } } });

    var dec = Decoder.initWithVersion(buf.items, .little, .v2);
    const value = try decodeAlloc(&dec, Mut, gpa);
    defer freeDecoded(Mut, &value, gpa);
    try testing.expectEqual(@as(u16, 0x0041), value.value.code.value);
    try testing.expectEqualSlices(u16, &text, value.value.text.value);
}

test "CDR long double matches the FastCDR binary128 layout" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var enc = Encoder.init(testing.allocator, &buf, .little);
    try enc.writeF128(1.5);
    try testing.expectEqualSlices(u8, &.{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x80, 0xff, 0x3f,
    }, buf.items);

    var dec = Decoder.init(buf.items, .little);
    try testing.expectEqual(@as(f128, 1.5), try dec.readF128());

    // XCDR2 caps the 8-byte CDR1 alignment at 4.
    buf.clearRetainingCapacity();
    var v2 = Encoder.initWithVersion(testing.allocator, &buf, .little, .v2);
    try v2.writeU8(0xaa);
    try v2.writeF128(-2.25);
    try testing.expectEqualSlices(u8, &.{
        0xaa, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x20, 0x00, 0xc0,
    }, buf.items);
    var v2_dec = Decoder.initWithVersion(buf.items, .little, .v2);
    try testing.expectEqual(@as(u8, 0xaa), try v2_dec.readU8());
    try testing.expectEqual(@as(f128, -2.25), try v2_dec.readF128());
}

test "CDR max serialized size for fixed and variable types" {
    const Fixed = struct { id: u32, flag: bool, big: u64 };
    try testing.expectEqual(@as(u32, 16), maxSerializedSize(Fixed).?);
    try testing.expectEqual(@as(u32, 4), maxSerializedSize(u32).?);
    try testing.expectEqual(@as(u32, 16), maxSerializedSize(f128).?);
    const WithString = struct { id: u32, name: Str };
    try testing.expect(maxSerializedSize(WithString) == null);
    const WithSlice = struct { values: []const u16 };
    try testing.expect(maxSerializedSize(WithSlice) == null);
    const ArraySample = struct { values: [3]u16 };
    try testing.expectEqual(@as(u32, 6), maxSerializedSize(ArraySample).?);
    const WithOptional = struct { maybe: ?u32 };
    try testing.expect(maxSerializedSize(WithOptional) == null);
}

test "bounded strings encode like Str and round trip with bounds" {
    const Bounded = BoundedStr(8);
    const gpa = testing.allocator;
    var bounded_buf: std.ArrayList(u8) = .empty;
    defer bounded_buf.deinit(gpa);
    var bounded_encoder = Encoder.init(gpa, &bounded_buf, .little);
    try bounded_encoder.write(Bounded{ .value = "hello" });

    var str_buf: std.ArrayList(u8) = .empty;
    defer str_buf.deinit(gpa);
    var str_encoder = Encoder.init(gpa, &str_buf, .little);
    try str_encoder.write(Str{ .value = "hello" });
    try testing.expectEqualSlices(u8, str_buf.items, bounded_buf.items);

    var decoder = Decoder.init(bounded_buf.items, .little);
    const decoded = try decoder.read(Bounded);
    try testing.expectEqualStrings("hello", decoded.value);

    var alloc_decoder = Decoder.init(bounded_buf.items, .little);
    const owned = try decodeAlloc(&alloc_decoder, Bounded, gpa);
    defer freeDecoded(Bounded, &owned, gpa);
    try testing.expectEqualStrings("hello", owned.value);
}

test "bounded sequences round trip through decodeAlloc" {
    const Bounded = @import("dds/xtypes.zig").Sequence(i32, 4);
    const gpa = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var encoder = Encoder.init(gpa, &buf, .little);
    const values = [_]i32{ 1, 2, 3 };
    try encoder.write(Bounded{ .items = @constCast(&values) });

    var decoder = Decoder.init(buf.items, .little);
    const decoded = try decodeAlloc(&decoder, Bounded, gpa);
    defer freeDecoded(Bounded, &decoded, gpa);
    try testing.expectEqualSlices(i32, &values, decoded.items);

    var slice_decoder = Decoder.init(buf.items, .little);
    const as_slice = try decodeAlloc(&slice_decoder, []const i32, gpa);
    defer freeDecoded([]const i32, &as_slice, gpa);
    try testing.expectEqualSlices(i32, &values, as_slice);
}

test "composite IDL defaults clone into owned arrays and sequences" {
    const Bounded = @import("dds/xtypes.zig").Sequence(bool, 3);
    const Octet3 = [3]u8;
    const Defaults = struct {
        bytes: Octet3 = [3]u8{ 0, 1, 255 },
        flags: Bounded = .{ .items = @constCast(&[_]bool{ false, true, false }) },
        labels: []const Str = &[_]Str{ .{ .value = "" }, .{ .value = "max value" } },
        pub const xtypes_member_defaults = .{
            .bytes = @as(Octet3, [3]u8{ 0, 1, 255 }),
            .flags = @as(Bounded, .{ .items = @constCast(&[_]bool{ false, true, false }) }),
        };
        pub fn xtypesDefaultValue() @This() {
            return .{
                .bytes = [3]u8{ 0, 1, 255 },
                .flags = .{ .items = @constCast(&[_]bool{ false, true, false }) },
                .labels = &[_]Str{ .{ .value = "" }, .{ .value = "max value" } },
            };
        }
    };
    const value = defaultValue(Defaults);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 1, 255 }, &value.bytes);
    try testing.expectEqual(@as(usize, 3), value.flags.items.len);
    try testing.expect(!value.flags.items[0] and value.flags.items[1] and !value.flags.items[2]);
    try testing.expectEqualStrings("", value.labels[0].value);
    try testing.expectEqualStrings("max value", value.labels[1].value);

    const cloned = try cloneDecoded(Defaults, value, testing.allocator);
    var mutable = cloned;
    defer freeDecoded(Defaults, &mutable, testing.allocator);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 1, 255 }, &cloned.bytes);
    try testing.expect(cloned.labels[1].value.ptr != value.labels[1].value.ptr);
    try testing.expectEqualStrings("max value", cloned.labels[1].value);
}
