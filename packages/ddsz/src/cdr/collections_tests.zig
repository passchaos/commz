//! Independent CycloneDDS and Fast-CDR collection wire oracles.
const std = @import("std");
const cdr = @import("../cdr.zig");
const xt = @import("../dds/xtypes.zig");
const testing = std.testing;

const Cell = struct { value: i32, label: cdr.Str };
const Color = enum(i32) { RED, GREEN, BLUE };
const Pair = xt.Alias([2]u32, "collections::Pair");
const Sequences = struct {
    ints: []const i32,
    wide: []const u64,
    text: []const cdr.Str,
    cells: []const Cell,
    colors: []const Color,
    nested: []const []const i32,
    pairs: []const Pair,
    tail: u32,
};
const ints = [_]i32{ 1, -2, 3 };
const wide = [_]u64{ 0x1122334455667788, 0x9988776655443322 };
const strings = [_]cdr.Str{ .{ .value = "one" }, .{ .value = "xy" } };
const cells = [_]Cell{ .{ .value = 7, .label = .{ .value = "cell" } }, .{ .value = 9, .label = .{ .value = "x" } } };
const colors = [_]Color{ .RED, .BLUE };
const nested = [_][]const i32{ &ints, &.{} };
const pairs = [_]Pair{ .{ .value = .{ 10, 11 } }, .{ .value = .{ 12, 13 } } };
const nonempty = Sequences{ .ints = &ints, .wide = &wide, .text = &strings, .cells = &cells, .colors = &colors, .nested = &nested, .pairs = &pairs, .tail = 99 };
const empty = Sequences{ .ints = &.{}, .wide = &.{}, .text = &.{}, .cells = &.{}, .colors = &.{}, .nested = &.{}, .pairs = &.{}, .tail = 99 };

fn check(value: anytype, comptime fixture: []const u8, comptime only_v2: bool) !void {
    return checkProfile(value, fixture, only_v2, .standard);
}

fn checkProfile(value: anytype, comptime fixture: []const u8, comptime only_v2: bool, profile: cdr.CollectionProfile) !void {
    inline for (.{ cdr.Version.v1, cdr.Version.v2 }) |version| {
        if (comptime !only_v2 or version == .v2) {
            inline for (.{ cdr.Endian.little, cdr.Endian.big }) |endian| {
                const filename = std.fmt.comptimePrint("testdata/collections/{s}.v{d}.{s}.bin", .{ fixture, if (version == .v2) @as(u8, 2) else @as(u8, 1), if (endian == .little) "le" else "be" });
                const expected = @embedFile(filename);
                var buffer: std.ArrayList(u8) = .empty;
                defer buffer.deinit(testing.allocator);
                var enc = cdr.Encoder.initWithProfile(testing.allocator, &buffer, endian, version, profile);
                try enc.write(value);
                try testing.expectEqualSlices(u8, expected, buffer.items);
                var dec = cdr.Decoder.initWithProfile(expected, endian, version, profile);
                const decoded = try cdr.decodeAlloc(&dec, @TypeOf(value), testing.allocator);
                defer cdr.freeDecoded(@TypeOf(value), &decoded, testing.allocator);
                try testing.expectEqual(expected.len, dec.pos);
                buffer.clearRetainingCapacity();
                try enc.write(decoded);
                try testing.expectEqualSlices(u8, expected, buffer.items);
            }
        }
    }
}

test "collection oracle sequences match CycloneDDS CDR1 and XCDR2" {
    try check(nonempty, "cyclone_sequences", false);
    try check(empty, "cyclone_empty", false);
}

test "collection oracle mutable sequences cover all collection length codes" {
    const Mutable = xt.Mutable(Sequences);
    try check(Mutable{ .value = nonempty }, "cyclone_mutable", true);
    try check(Mutable{ .value = empty }, "cyclone_mutable_empty", true);
}

test "collection oracle standalone strings structs nested sequences and arrays match Fast-CDR" {
    try check(@as([]const cdr.Str, &strings), "fastcdr_strings", false);
    try check(@as([]const Cell, &cells), "fastcdr_cells", false);
    try check(@as([]const []const i32, &nested), "fastcdr_nested", false);
    try check(@as([]const Pair, &pairs), "fastcdr_pairs", false);
}

test "collection oracle bulk scalars preserve bool integer floating and binary128 values" {
    try check(@as([]const bool, &.{ true, false, true }), "fastcdr_bools", false);
    try check(@as([]const i16, &.{ -5, 123 }), "fastcdr_shorts", false);
    try check(@as([]const f32, &.{ 1.5, -2.25 }), "fastcdr_floats", false);
    try check(@as([]const f64, &.{ 1.5, -2.25 }), "fastcdr_doubles", false);
    try check(@as([]const f128, &.{ 1.5, -2.25 }), "fastcdr_quads", false);
    var dec = cdr.Decoder.initWithVersion(&.{ 2, 0, 0, 0, 0, 2 }, .little, .v2);
    try testing.expectError(error.InvalidBoolean, cdr.decodeAlloc(&dec, []bool, testing.allocator));
}

test "collection oracle maps follow primitive and Entry-sequence layouts" {
    const Primitive = xt.Map(u32, u64, 0);
    var primitive = [_]Primitive.Entry{ .{ .key = 1, .value = wide[0] }, .{ .key = 2, .value = wide[1] } };
    try check(Primitive{ .entries = &primitive }, "fastcdr_map_primitive", false);
    const Strings = xt.Map(cdr.Str, u32, 0);
    var string_entries = [_]Strings.Entry{ .{ .key = .{ .value = "alpha" }, .value = 1 }, .{ .key = .{ .value = "beta" }, .value = 2 } };
    try check(Strings{ .entries = &string_entries }, "cyclone_map_string_primitive", false);
    const SeqMap = xt.Map(cdr.Str, []const u64, 0);
    var sequence_entries = [_]SeqMap.Entry{ .{ .key = .{ .value = "alpha" }, .value = &wide }, .{ .key = .{ .value = "beta" }, .value = &.{} } };
    try check(SeqMap{ .entries = &sequence_entries }, "cyclone_map_string_sequence", false);
    try check(SeqMap{ .entries = &sequence_entries }, "fastcdr_map_string_sequence", false);
}

test "collection oracle vendor map divergence remains explicit" {
    const standard = @embedFile("testdata/collections/cyclone_map_string_primitive.v2.le.bin");
    const vendor = @embedFile("testdata/collections/fastcdr_map_string_primitive_vendor.v2.le.bin");
    try testing.expect(!std.mem.eql(u8, standard, vendor));
    try testing.expectEqualSlices(u8, standard[4..], vendor);
}

test "collection Fast-CDR profile decodes vendor enum and string-key map bytes" {
    try checkProfile(@as([]const Color, &colors), "fastcdr_colors_vendor", false, .fast_cdr_2);
    const Alias = xt.Alias(Color, "ColorAlias");
    try checkProfile(@as([]const Alias, &.{ .{ .value = .RED }, .{ .value = .BLUE } }), "fastcdr_colors_vendor", false, .fast_cdr_2);
    const Map = xt.Map(cdr.Str, u32, 0);
    var entries = [_]Map.Entry{ .{ .key = .{ .value = "alpha" }, .value = 1 }, .{ .key = .{ .value = "beta" }, .value = 2 } };
    try checkProfile(Map{ .entries = &entries }, "fastcdr_map_string_primitive_vendor", false, .fast_cdr_2);
    // A headerless frame cannot be inferred reliably; the default codec
    // remains strict and the caller explicitly identifies the peer dialect.
    var dec = cdr.Decoder.initWithVersion(@embedFile("testdata/collections/fastcdr_colors_vendor.v2.le.bin"), .little, .v2);
    try testing.expectError(error.EndOfBuffer, cdr.decodeAlloc(&dec, []Color, testing.allocator));
}

test "collection Fast-CDR profile propagates into mutable members arrays and bitmasks" {
    const Map = xt.Map(cdr.Str, u32, 0);
    const ProfileSample = struct { id: u32, colors: []const Color, attrs: Map, tail: u32 };
    var entries = [_]Map.Entry{ .{ .key = .{ .value = "alpha" }, .value = 1 }, .{ .key = .{ .value = "beta" }, .value = 2 } };
    const value = ProfileSample{ .id = 42, .colors = &colors, .attrs = .{ .entries = &entries }, .tail = 99 };
    const empty_value = ProfileSample{ .id = 42, .colors = &.{}, .attrs = .{ .entries = &.{} }, .tail = 99 };
    const Mutable = xt.Mutable(ProfileSample);
    try checkProfile(value, "../fastcdr_profile/profile", false, .fast_cdr_2);
    try checkProfile(empty_value, "../fastcdr_profile/profile_empty", false, .fast_cdr_2);
    try checkProfile(Mutable{ .value = value }, "../fastcdr_profile/profile_mutable", true, .fast_cdr_2);
    try checkProfile(Mutable{ .value = empty_value }, "../fastcdr_profile/profile_mutable_empty", true, .fast_cdr_2);
    try checkProfile([2]Color{ .RED, .BLUE }, "../fastcdr_profile/enum_array", false, .fast_cdr_2);
    const Bits = packed struct(u16) { first: bool, second: bool, _reserved: u14 = 0 };
    try checkProfile(@as([]const Bits, &.{ .{ .first = true, .second = false }, .{ .first = false, .second = true } }), "../fastcdr_profile/bitmask_holder", false, .fast_cdr_2);
}

test "collection oracle flat scalar structs preserve alignment and omit cached fields" {
    const Flat = struct {
        pub const xtypes_non_serialized = &[_][]const u8{"cache"};
        cache: u32 = 123,
        flag: u8,
        fixed: u64,
        shorts: [3]i16,
        values: []const u64,
        marker: f32,
    };
    try check(Flat{ .flag = 0xab, .fixed = wide[0], .shorts = .{ -5, 123, 7 }, .values = &wide, .marker = 1.5 }, "fastcdr_flat", false);
    try check(Flat{ .flag = 0xab, .fixed = wide[0], .shorts = .{ -5, 123, 7 }, .values = &.{}, .marker = 1.5 }, "fastcdr_flat_empty", false);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(testing.allocator);
    try buffer.appendSlice(testing.allocator, &.{ 8, 9, 10 });
    var enc = cdr.Encoder.initWithVersion(testing.allocator, &buffer, .little, .v1);
    try enc.write(Flat{ .flag = 0xab, .fixed = wide[0], .shorts = .{ -5, 123, 7 }, .values = &wide, .marker = 1.5 });
    try testing.expectEqualSlices(u8, @embedFile("testdata/collections/fastcdr_flat.v1.le.bin"), buffer.items[3..]);
}

test "collection zero-sized aggregates are counted without fictitious element bytes" {
    const Empty = struct {};
    const MutableEmpty = xt.Mutable(Empty);
    const values = [_]Empty{ .{}, .{} };
    const mutable_values = [_]MutableEmpty{ .{ .value = .{} }, .{ .value = .{} } };
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(testing.allocator);
    var enc = cdr.Encoder.initWithVersion(testing.allocator, &buffer, .little, .v2);
    try enc.write(@as([]const Empty, &values));
    var dec = cdr.Decoder.initWithVersion(buffer.items, .little, .v2);
    const decoded = try cdr.decodeAlloc(&dec, []Empty, testing.allocator);
    defer cdr.freeDecoded([]Empty, &decoded, testing.allocator);
    try testing.expectEqual(@as(usize, 2), decoded.len);
    try testing.expectEqual(buffer.items.len, dec.pos);
    buffer.clearRetainingCapacity();
    try enc.write(@as([]const MutableEmpty, &mutable_values));
    dec = cdr.Decoder.initWithVersion(buffer.items, .little, .v2);
    const decoded_mutable = try cdr.decodeAlloc(&dec, []MutableEmpty, testing.allocator);
    defer cdr.freeDecoded([]MutableEmpty, &decoded_mutable, testing.allocator);
    try testing.expectEqual(@as(usize, 2), decoded_mutable.len);
    try testing.expectEqual(buffer.items.len, dec.pos);
}

test "collection bounds and truncated values release owned allocations" {
    const source = @embedFile("testdata/collections/cyclone_sequences.v2.le.bin");
    for (0..source.len) |cut| {
        var dec = cdr.Decoder.initWithVersion(source[0..cut], .little, .v2);
        if (cdr.decodeAlloc(&dec, Sequences, testing.allocator)) |value| {
            defer cdr.freeDecoded(Sequences, &value, testing.allocator);
            return error.TruncatedCollectionAccepted;
        } else |_| {}
    }
    const Bounded = xt.Sequence(cdr.Str, 1);
    var items = strings;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(testing.allocator);
    var enc = cdr.Encoder.initWithVersion(testing.allocator, &buffer, .little, .v2);
    try testing.expectError(error.Overflow, enc.write(Bounded{ .items = &items }));
    var dec = cdr.Decoder.initWithVersion(@embedFile("testdata/collections/fastcdr_strings.v2.le.bin"), .little, .v2);
    try testing.expectError(error.Overflow, cdr.decodeAlloc(&dec, Bounded, testing.allocator));

    const SeqMap = xt.Map(cdr.Str, []const u64, 0);
    const map_source = @embedFile("testdata/collections/cyclone_map_string_sequence.v2.le.bin");
    var bad_map: [map_source.len]u8 = map_source.*;
    std.mem.writeInt(u32, bad_map[20..24], std.math.maxInt(u32), .little);
    dec = cdr.Decoder.initWithVersion(&bad_map, .little, .v2);
    try testing.expectError(error.EndOfBuffer, cdr.decodeAlloc(&dec, SeqMap, testing.allocator));
}

test "mutable collection unknown members skip LC7 and respect must-understand" {
    const Subset = xt.Mutable(struct {
        pub const xtypes_member_ids = [_]u32{7};
        tail: u32,
    });
    const source = @embedFile("testdata/collections/cyclone_mutable.v2.le.bin");
    var dec = cdr.Decoder.initWithVersion(source, .little, .v2);
    try testing.expectEqual(@as(u32, 99), (try dec.read(Subset)).value.tail);
    try testing.expectEqual(source.len, dec.pos);
    dec = cdr.Decoder.initWithVersion(source, .little, .v2);
    const owned = try cdr.decodeAlloc(&dec, Subset, testing.allocator);
    defer cdr.freeDecoded(Subset, &owned, testing.allocator);
    try testing.expectEqual(@as(u32, 99), owned.value.tail);
    var bad: [source.len]u8 = source.*;
    bad[7] |= 0x80;
    dec = cdr.Decoder.initWithVersion(&bad, .little, .v2);
    try testing.expectError(error.UnknownMustUnderstandMember, dec.read(Subset));
    dec = cdr.Decoder.initWithVersion(&bad, .little, .v2);
    try testing.expectError(error.UnknownMustUnderstandMember, cdr.decodeAlloc(&dec, Subset, testing.allocator));
}

test "mutable collection member lengths bound scalar decoding" {
    const Scalar = xt.Mutable(struct { value: u32 });
    const too_short = [_]u8{ 8, 0, 0, 0, 0, 0, 0, 0x10, 42, 0, 0, 0 };
    var dec = cdr.Decoder.initWithVersion(&too_short, .little, .v2);
    try testing.expectError(error.EndOfBuffer, dec.read(Scalar));
    dec = cdr.Decoder.initWithVersion(&too_short, .little, .v2);
    try testing.expectError(error.EndOfBuffer, cdr.decodeAlloc(&dec, Scalar, testing.allocator));
    const too_long = [_]u8{ 16, 0, 0, 0, 0, 0, 0, 0x40, 8, 0, 0, 0, 42, 0, 0, 0, 0, 0, 0, 0 };
    dec = cdr.Decoder.initWithVersion(&too_long, .little, .v2);
    try testing.expectError(error.InvalidSubmessage, dec.read(Scalar));
    dec = cdr.Decoder.initWithVersion(&too_long, .little, .v2);
    try testing.expectError(error.InvalidSubmessage, cdr.decodeAlloc(&dec, Scalar, testing.allocator));
}
