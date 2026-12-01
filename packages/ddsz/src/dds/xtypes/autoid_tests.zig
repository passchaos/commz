//! Cross-check autoid against CycloneDDS 0.10.5 generated metadata and bytes.
const std = @import("std");
const xt = @import("../xtypes.zig");
const cdr = @import("../../cdr.zig");

const HashedInner = struct {
    pub const xtypes_autoid_hash = true;
    first: i32,
    second: cdr.Str,
};
const Hashed = xt.MutableNamed(HashedInner, "demo::Hashed");
const Envelope = struct { sample: Hashed, items: [2]Hashed, tail: i32 };
const MixedInner = struct {
    pub const xtypes_member_ids = [_]u32{ 9, 10, xt.member_ids.hash("second") };
    pub const xtypes_hash_ids = .{.{ .name = "renamed", .value = "second" }};
    first: i32,
    next: i32,
    renamed: cdr.Str,
};
const Mixed = xt.MutableNamed(MixedInner, "ids::Mixed");
const ReorderedInner = struct {
    pub const xtypes_autoid_hash = true;
    second: cdr.Str,
    first: i32,
};
const Reordered = xt.MutableNamed(ReorderedInner, "ids::Reordered");
const HashedUnion = struct {
    pub const xtypes_autoid_hash = true;
    pub const xtypes_hash_ids = .{.{ .name = "second", .value = "second" }};
    pub const xtypes_union = xt.UnionInfo{
        .discriminator = i32,
        .name = "ids::HashedUnion",
        .cases = &.{
            .{ .field = "first", .labels = &.{1} },
            .{ .field = "second", .is_default = true },
        },
    };
    discriminator: i32,
    payload: union(enum) { first: i32, second: cdr.Str },
};

fn metadata(comptime T: type, comptime type_name: []const u8, comptime fixture: []const u8) !void {
    const set = xt.buildTypeSet(T, &.{}, type_name).?;
    try std.testing.expectEqualSlices(u8, @embedFile("testdata/autoid/" ++ fixture ++ ".minimal.bin"), set.rootMinimal());
    try std.testing.expectEqualSlices(u8, @embedFile("testdata/autoid/" ++ fixture ++ ".complete.bin"), set.rootComplete());
    const info = xt.typeInformationSet(&set);
    try std.testing.expectEqualSlices(u8, @embedFile("testdata/autoid/" ++ fixture ++ ".info.bin"), info.slice());
}

test "hash and mixed member TypeObjects match CycloneDDS exactly" {
    try metadata(Hashed, "demo::Hashed", "demo_Hashed");
    try metadata(Mixed, "ids::Mixed", "ids_Mixed");
    try metadata(Reordered, "ids::Reordered", "ids_Reordered");
    try metadata(HashedUnion, "ids::HashedUnion", "ids_HashedUnion");
}

fn payload(value: anytype, comptime fixture: []const u8) !void {
    inline for (.{ std.builtin.Endian.little, std.builtin.Endian.big }) |endian| {
        const suffix = if (endian == .little) "le" else "be";
        const expected = @embedFile("testdata/autoid/" ++ fixture ++ "." ++ suffix ++ ".bin");
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(std.testing.allocator);
        var enc = cdr.Encoder.initWithVersion(std.testing.allocator, &buffer, endian, .v2);
        try enc.write(value);
        try std.testing.expectEqualSlices(u8, expected, buffer.items);
        var borrowed = cdr.Decoder.initWithVersion(expected, endian, .v2);
        const borrowed_value = try borrowed.read(@TypeOf(value));
        buffer.clearRetainingCapacity();
        try enc.write(borrowed_value);
        try std.testing.expectEqualSlices(u8, expected, buffer.items);
        try std.testing.expectEqual(expected.len, borrowed.pos);
        var dec = cdr.Decoder.initWithVersion(expected, endian, .v2);
        const decoded = try cdr.decodeAlloc(&dec, @TypeOf(value), std.testing.allocator);
        defer cdr.freeDecoded(@TypeOf(value), &decoded, std.testing.allocator);
        buffer.clearRetainingCapacity();
        try enc.write(decoded);
        try std.testing.expectEqualSlices(u8, expected, buffer.items);
        try std.testing.expectEqual(expected.len, dec.pos);
    }
}

test "truncated nested mutable arrays release partially decoded values" {
    const bytes = @embedFile("testdata/autoid/envelope.le.bin");
    for (0..bytes.len) |cut| {
        var dec = cdr.Decoder.initWithVersion(bytes[0..cut], .little, .v2);
        if (cdr.decodeAlloc(&dec, Envelope, std.testing.allocator)) |value| {
            defer cdr.freeDecoded(Envelope, &value, std.testing.allocator);
            return error.TruncatedPayloadAccepted;
        } else |_| {}
    }
}

test "hash member payload and nested mutable padding match CycloneDDS LE and BE" {
    try payload(Hashed{ .value = .{ .first = 42, .second = .{ .value = "hashed" } } }, "hashed");
    try payload(Mixed{ .value = .{ .first = 42, .next = 43, .renamed = .{ .value = "hashed" } } }, "mixed");
    try payload(Reordered{ .value = .{ .second = .{ .value = "hashed" }, .first = 42 } }, "reordered");
    try payload(HashedUnion{ .discriminator = 1, .payload = .{ .first = 42 } }, "union");
    try payload(Envelope{
        .sample = .{ .value = .{ .first = 42, .second = .{ .value = "x" } } },
        .items = .{
            .{ .value = .{ .first = 7, .second = .{ .value = "ab" } } },
            .{ .value = .{ .first = 9, .second = .{ .value = "abc" } } },
        },
        .tail = 99,
    }, "envelope");
}

test "hashed mutable members retain identity when reordered" {
    const a = xt.buildTypeSet(Hashed, &.{}, "demo::Hashed").?;
    const b = xt.buildTypeSet(Reordered, &.{}, "ids::Reordered").?;
    const ap = xt.parseMinimalStruct(a.rootMinimal()).?;
    const bp = xt.parseMinimalStruct(b.rootMinimal()).?;
    try std.testing.expect(xt.assignable(&ap, &bp));
    try std.testing.expect(xt.assignable(&bp, &ap));
    var dec = cdr.Decoder.initWithVersion(@embedFile("testdata/autoid/reordered.le.bin"), .little, .v2);
    const decoded = try dec.read(Hashed);
    try std.testing.expectEqual(@as(i32, 42), decoded.value.first);
    try std.testing.expectEqualStrings("hashed", decoded.value.second.value);

    // The policy flag records how ids were chosen; structural assignability
    // uses the resulting ids, including an explicit sequential equivalent.
    const ExplicitInner = struct {
        pub const xtypes_member_ids = [_]u32{ xt.member_ids.hash("first"), xt.member_ids.hash("second") };
        first: i32,
        second: cdr.Str,
    };
    const explicit = xt.buildTypeSet(xt.Mutable(ExplicitInner), &.{}, "Explicit").?;
    const ep = xt.parseMinimalStruct(explicit.rootMinimal()).?;
    try std.testing.expect(xt.assignable(&ap, &ep));
    try std.testing.expect(xt.assignable(&ep, &ap));
}

test "mutable union member ids agree with TypeObjects and reject mismatched headers" {
    const MutableUnion = struct {
        pub const xtypes_member_ids = [_]u32{ 9, 27 };
        pub const xtypes_union = xt.UnionInfo{
            .discriminator = i32,
            .extensibility = .mutable,
            .cases = &.{ .{ .field = "first", .labels = &.{1} }, .{ .field = "second", .is_default = true } },
        };
        discriminator: i32,
        payload: union(enum) { first: i32, second: cdr.Str },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.initWithVersion(std.testing.allocator, &buf, .little, .v2);
    try enc.write(MutableUnion{ .discriminator = 1, .payload = .{ .first = 42 } });
    try std.testing.expectEqual(@as(u32, 9), std.mem.readInt(u32, buf.items[12..16], .little) & xt.member_ids.mask);
    const set = xt.buildTypeSet(MutableUnion, &.{}, "MutableUnion").?;
    const parsed = xt.parseMinimalUnion(set.rootMinimal()).?;
    try std.testing.expectEqual(@as(u32, 9), parsed.members[0].id);
    try std.testing.expectEqual(@as(u32, 27), parsed.members[1].id);
    var dec = cdr.Decoder.initWithVersion(buf.items, .little, .v2);
    try std.testing.expectEqual(@as(i32, 42), (try dec.read(MutableUnion)).payload.first);
    buf.items[12] = 27;
    dec = cdr.Decoder.initWithVersion(buf.items, .little, .v2);
    try std.testing.expectError(error.InvalidSubmessage, dec.read(MutableUnion));
}
