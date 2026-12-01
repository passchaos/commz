//! DDS key serialization and KeyHash computation.
//!
//! DDS 1.4 §9.6.3.8: key fields are serialized with big-endian CDR. If the
//! serialized key is at most 16 bytes it becomes the KeyHash padded with
//! zeros; otherwise the KeyHash is the MD5 digest of the serialized key.

const std = @import("std");
const cdr = @import("../cdr.zig");

/// Strip XTypes wrapper layers (`Alias`, `Appendable`, `Mutable`) so key
/// fields are looked up on the struct that actually declares them.
pub fn layoutType(comptime T: type) type {
    if (@typeInfo(T) != .@"struct") return T;
    if (@hasDecl(T, "xtypes_alias_target")) return layoutType(T.xtypes_alias_target);
    if (@hasDecl(T, "xtypes_extensible_inner")) return layoutType(T.xtypes_extensible_inner);
    if (@hasDecl(T, "xtypes_mutable_inner")) return layoutType(T.xtypes_mutable_inner);
    return T;
}

/// Wrap an inner value back into the original wrapper layers.
pub fn wrapValue(comptime T: type, inner: layoutType(T)) T {
    if (@typeInfo(T) != .@"struct") return inner;
    if (@hasDecl(T, "xtypes_alias_target")) return .{ .value = wrapValue(T.xtypes_alias_target, inner) };
    if (@hasDecl(T, "xtypes_extensible_inner")) return .{ .value = wrapValue(T.xtypes_extensible_inner, inner) };
    if (@hasDecl(T, "xtypes_mutable_inner")) return .{ .value = wrapValue(T.xtypes_mutable_inner, inner) };
    return inner;
}

pub fn unwrapValue(comptime T: type, value: T) layoutType(T) {
    if (@typeInfo(T) != .@"struct") return value;
    if (@hasDecl(T, "xtypes_alias_target")) return unwrapValue(T.xtypes_alias_target, value.value);
    if (@hasDecl(T, "xtypes_extensible_inner")) return unwrapValue(T.xtypes_extensible_inner, value.value);
    if (@hasDecl(T, "xtypes_mutable_inner")) return unwrapValue(T.xtypes_mutable_inner, value.value);
    return value;
}

/// Key fields of a nested keyed struct, or null when the type is not a
/// keyed struct.
pub fn nestedKeyFields(comptime T: type) ?[]const []const u8 {
    const Layout = layoutType(T);
    if (@typeInfo(Layout) != .@"struct") return null;
    if (!@hasDecl(Layout, "xtypes_key_fields")) return null;
    const fields = Layout.xtypes_key_fields;
    if (fields.len == 0) return null;
    return fields;
}

pub fn validate(comptime T: type, comptime key_fields: []const []const u8) void {
    const Layout = layoutType(T);
    inline for (key_fields) |key| {
        var found = false;
        inline for (std.meta.fields(Layout)) |field| {
            if (std.mem.eql(u8, key, field.name)) {
                found = true;
                if (comptime nestedKeyFields(field.type)) |nested| validate(field.type, nested);
            }
        }
        if (!found) @compileError("unknown key field: " ++ key);
    }
}

fn isKeyField(comptime key_fields: []const []const u8, comptime name: []const u8) bool {
    inline for (key_fields) |key| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// Serialize the key fields of `value` in declaration order using big-endian
/// CDR without an encapsulation header.
fn serializeKeyInto(
    comptime T: type,
    comptime key_fields: []const []const u8,
    value: T,
    encoder: *cdr.Encoder,
) !void {
    const inner = unwrapValue(T, value);
    inline for (std.meta.fields(layoutType(T))) |field| {
        if (!comptime isKeyField(key_fields, field.name)) continue;
        if (comptime nestedKeyFields(field.type)) |nested| {
            try serializeKeyInto(field.type, nested, @field(inner, field.name), encoder);
        } else {
            try encoder.write(@field(inner, field.name));
        }
    }
}

pub fn serializeKey(
    comptime T: type,
    comptime key_fields: []const []const u8,
    value: T,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
) !void {
    comptime validate(T, key_fields);
    out.clearRetainingCapacity();
    var encoder = cdr.Encoder.init(gpa, out, .big);
    try serializeKeyInto(T, key_fields, value, &encoder);
}

/// Decode key fields serialized by `serializeKey` back into `T`. Non-key
/// fields are zero-initialized, matching the DDS rule that only key members
/// of a `get_key_value` result are meaningful. Variable-length key members
/// borrow from `bytes` and must not outlive it.
fn deserializeKeyInto(
    comptime T: type,
    comptime key_fields: []const []const u8,
    decoder: *cdr.Decoder,
) !T {
    const Layout = layoutType(T);
    var inner: Layout = std.mem.zeroes(Layout);
    inline for (std.meta.fields(Layout)) |field| {
        if (!comptime isKeyField(key_fields, field.name)) continue;
        if (comptime nestedKeyFields(field.type)) |nested| {
            @field(inner, field.name) = try deserializeKeyInto(field.type, nested, decoder);
        } else {
            @field(inner, field.name) = try decoder.read(field.type);
        }
    }
    return wrapValue(T, inner);
}

pub fn deserializeKey(
    comptime T: type,
    comptime key_fields: []const []const u8,
    bytes: []const u8,
) !T {
    comptime validate(T, key_fields);
    var decoder = cdr.Decoder.init(bytes, .big);
    return deserializeKeyInto(T, key_fields, &decoder);
}

/// Runtime key-field predicate for callers that carry the key list as data.
fn isKeyRuntime(fields: []const []const u8, name: []const u8) bool {
    for (fields) |key| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// Runtime variant of `serializeKey` for a key-field list known only at
/// runtime.
pub fn serializeKeyFields(
    comptime T: type,
    fields: []const []const u8,
    value: T,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
) !void {
    out.clearRetainingCapacity();
    var encoder = cdr.Encoder.init(gpa, out, .big);
    const inner = unwrapValue(T, value);
    inline for (std.meta.fields(layoutType(T))) |field| {
        if (isKeyRuntime(fields, field.name)) try encoder.write(@field(inner, field.name));
    }
}

/// Runtime variant of `deserializeKey` for a key-field list known only at
/// runtime.
pub fn deserializeKeyFields(
    comptime T: type,
    fields: []const []const u8,
    bytes: []const u8,
) !T {
    const Layout = layoutType(T);
    var decoder = cdr.Decoder.init(bytes, .big);
    var inner: Layout = std.mem.zeroes(Layout);
    inline for (std.meta.fields(Layout)) |field| {
        if (isKeyRuntime(fields, field.name)) {
            @field(inner, field.name) = try decoder.read(field.type);
        }
    }
    return wrapValue(T, inner);
}

/// Owned variant of `deserializeKey`: variable-length key fields (strings,
/// wide strings, sequences) are allocated with `gpa`. Release the result with
/// `cdr.freeDecoded(T, &value, gpa)`.
fn deserializeKeyAllocInto(
    comptime T: type,
    comptime key_fields: []const []const u8,
    decoder: *cdr.Decoder,
    gpa: std.mem.Allocator,
) !T {
    const Layout = layoutType(T);
    var inner: Layout = std.mem.zeroes(Layout);
    var decoded = [_]bool{false} ** std.meta.fields(Layout).len;
    errdefer {
        inline for (std.meta.fields(Layout), 0..) |field, index| {
            if (decoded[index]) cdr.freeDecoded(field.type, &@field(inner, field.name), gpa);
        }
    }
    inline for (std.meta.fields(Layout), 0..) |field, index| {
        if (comptime isKeyField(key_fields, field.name)) {
            if (comptime nestedKeyFields(field.type)) |nested| {
                @field(inner, field.name) = try deserializeKeyAllocInto(field.type, nested, decoder, gpa);
            } else {
                @field(inner, field.name) = try cdr.decodeAlloc(decoder, field.type, gpa);
            }
            decoded[index] = true;
        }
    }
    return wrapValue(T, inner);
}

pub fn deserializeKeyAlloc(
    comptime T: type,
    comptime key_fields: []const []const u8,
    bytes: []const u8,
    gpa: std.mem.Allocator,
) !T {
    comptime validate(T, key_fields);
    var decoder = cdr.Decoder.init(bytes, .big);
    return deserializeKeyAllocInto(T, key_fields, &decoder, gpa);
}

/// Runtime variant of `deserializeKeyAlloc` for a key-field list known only
/// at runtime.
pub fn deserializeKeyFieldsAlloc(
    comptime T: type,
    fields: []const []const u8,
    bytes: []const u8,
    gpa: std.mem.Allocator,
) !T {
    const Layout = layoutType(T);
    var decoder = cdr.Decoder.init(bytes, .big);
    var inner: Layout = std.mem.zeroes(Layout);
    var decoded = [_]bool{false} ** std.meta.fields(Layout).len;
    errdefer {
        inline for (std.meta.fields(Layout), 0..) |field, index| {
            if (decoded[index]) cdr.freeDecoded(field.type, &@field(inner, field.name), gpa);
        }
    }
    inline for (std.meta.fields(Layout), 0..) |field, index| {
        if (isKeyRuntime(fields, field.name)) {
            @field(inner, field.name) = try cdr.decodeAlloc(&decoder, field.type, gpa);
            decoded[index] = true;
        }
    }
    return wrapValue(T, inner);
}

/// Compute the 16-byte DDS KeyHash from bytes produced by `serializeKey`.
pub fn hashBytes(bytes: []const u8) [16]u8 {
    var out = [_]u8{0} ** 16;
    if (bytes.len <= out.len) {
        @memcpy(out[0..bytes.len], bytes);
        return out;
    }
    std.crypto.hash.Md5.hash(bytes, &out, .{});
    return out;
}

/// Compute the 16-byte DDS KeyHash (also the instance handle) for `value`.
pub fn hash(
    comptime T: type,
    comptime key_fields: []const []const u8,
    value: T,
    gpa: std.mem.Allocator,
) ![16]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try serializeKey(T, key_fields, value, gpa, &buf);
    return hashBytes(buf.items);
}

const TestKeyed = struct {
    id: u32,
    name: cdr.Str,
    ignored: u16,
};

test "short keys are padded to sixteen bytes" {
    const value = TestKeyed{ .id = 0x01020304, .name = .{ .value = "x" }, .ignored = 0xffff };
    const key_hash = try hash(TestKeyed, &.{"id"}, value, std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &key_hash);
}

test "string keys longer than sixteen bytes use MD5" {
    const value = TestKeyed{ .id = 0, .name = .{ .value = "0123456789abcdef" }, .ignored = 0 };
    const key_hash = try hash(TestKeyed, &.{"name"}, value, std.testing.allocator);
    const expected = [_]u8{ 0x7d, 0x22, 0xdd, 0xe6, 0x3b, 0xbb, 0x21, 0x40, 0x15, 0xe3, 0x2a, 0x61, 0x82, 0x95, 0xb6, 0xa3 };
    try std.testing.expectEqualSlices(u8, &expected, &key_hash);
}

test "key serialization follows declaration order" {
    const value = TestKeyed{ .id = 7, .name = .{ .value = "ab" }, .ignored = 9 };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    // The key field list order does not matter: DDS serializes key members in
    // declaration order (id then name), skipping non-key fields.
    try serializeKey(TestKeyed, &.{ "name", "id" }, value, std.testing.allocator, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0,   0,   0, 7,
        0,   0,   0, 3,
        'a', 'b', 0,
    }, buf.items);
}

test "deserializeKey restores key fields and zeroes the rest" {
    const value = TestKeyed{ .id = 7, .name = .{ .value = "ab" }, .ignored = 9 };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try serializeKey(TestKeyed, &.{ "id", "name" }, value, std.testing.allocator, &buf);

    const decoded = try deserializeKey(TestKeyed, &.{ "id", "name" }, buf.items);
    try std.testing.expectEqual(@as(u32, 7), decoded.id);
    try std.testing.expectEqualStrings("ab", decoded.name.value);
    try std.testing.expectEqual(@as(u16, 0), decoded.ignored);
}

test "key serialization unwraps XTypes wrapper layers" {
    const AppendableKeyed = struct {
        pub const xtypes_extensible_inner = TestKeyed;
        value: TestKeyed,
    };
    const MutableKeyed = struct {
        pub const xtypes_mutable_inner = AppendableKeyed;
        value: AppendableKeyed,
    };
    const AliasKeyed = struct {
        pub const xtypes_alias_target = MutableKeyed;
        value: MutableKeyed,
    };
    const value = AliasKeyed{
        .value = .{ .value = .{ .value = .{ .id = 0x01020304, .name = .{ .value = "ab" }, .ignored = 9 } } },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try serializeKey(AliasKeyed, &.{"id"}, value, std.testing.allocator, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, buf.items);

    const decoded = try deserializeKey(AliasKeyed, &.{"id"}, buf.items);
    try std.testing.expectEqual(@as(u32, 0x01020304), decoded.value.value.value.id);
    try std.testing.expectEqual(@as(u16, 0), decoded.value.value.value.ignored);
}

test "nested keyed structs serialize only the nested key fields" {
    const Inner = struct {
        pub const xtypes_key_fields = &[_][]const u8{"id"};
        id: u32,
        ignored: u32,
    };
    const Outer = struct {
        pub const xtypes_key_fields = &[_][]const u8{ "inner", "tag" };
        inner: Inner,
        tag: u16,
    };
    const value = Outer{ .inner = .{ .id = 7, .ignored = 9 }, .tag = 0x0102 };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try serializeKey(Outer, Outer.xtypes_key_fields, value, std.testing.allocator, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 7, 1, 2 }, buf.items);

    const decoded = try deserializeKeyAlloc(Outer, Outer.xtypes_key_fields, buf.items, std.testing.allocator);
    defer cdr.freeDecoded(Outer, &decoded, std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 7), decoded.inner.id);
    try std.testing.expectEqual(@as(u32, 0), decoded.inner.ignored);
    try std.testing.expectEqual(@as(u16, 0x0102), decoded.tag);
}
