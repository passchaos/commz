const std = @import("std");
const xt = @import("../xtypes.zig");
const cdr = @import("../../cdr.zig");
const conversion = @import("complete_to_minimal.zig");
const client = @import("type_lookup_client.zig");

const Mappings = struct {
    items: []const conversion.Mapping,
    fn lookup(raw: *anyopaque, id: xt.TypeIdRef) ?xt.TypeIdRef {
        const self: *Mappings = @ptrCast(@alignCast(raw));
        for (self.items) |mapping| if (std.meta.eql(mapping.complete, id)) return mapping.minimal;
        return null;
    }
    fn resolver(self: *Mappings) conversion.Resolver {
        return .{ .context = self, .lookup = lookup };
    }
};

fn checkSet(comptime T: type) !void {
    const set = xt.buildTypeSet(T, &.{}, "ConversionSample").?;
    var mappings: [xt.MAX_TYPE_SET]conversion.Mapping = undefined;
    for (0..set.count) |i| mappings[i] = .{
        .complete = .{ .kind = xt.EK_COMPLETE, .hash = set.complete_hashes[i] },
        .minimal = .{ .kind = xt.EK_MINIMAL, .hash = set.hashes[i] },
    };
    var resolver = Mappings{ .items = mappings[0..set.count] };
    for (0..set.count) |i| {
        const result = try conversion.convert(set.complete[i].slice(), resolver.resolver());
        try std.testing.expectEqualSlices(u8, set.minimal[i].slice(), result.slice());
    }
}

test "Complete conversion preserves all supported named kinds and nested collection IDs" {
    const Color = enum(u32) { RED, GREEN, BLUE };
    const Alias = xt.Alias(Color, "ColorAlias");
    const Flags = packed struct(u16) {
        a: bool,
        b: bool,
        _padding: u14,
    };
    const Bits = struct {
        code: u8,
        pub const xtypes_bitset_fields = .{.{ .name = "code", .bits = 3 }};
    };
    const Inner = struct { value: i32 };
    const Root = struct {
        color: Color,
        alias: Alias,
        flags: Flags,
        bits: Bits,
        inner: Inner,
        sequences: []const Alias,
        arrays: [2]Color,
        maps: xt.Map(cdr.Str, Color, 20),
        nested: xt.Map(Color, xt.Sequence(Alias, 12), 10),
    };
    try checkSet(Root);
    try checkSet(xt.AppendableNamed(Root, "AppendableRoot"));
    try checkSet(xt.MutableNamed(Root, "MutableRoot"));
    const Union = union(enum) { color: Color, count: u32 };
    try checkSet(Union);
}

test "Complete conversion agrees with independent CycloneDDS autoid objects" {
    inline for (.{ "demo_Hashed", "ids_Mixed", "ids_Reordered" }) |name| {
        const complete = @embedFile("testdata/autoid/" ++ name ++ ".complete.bin");
        const minimal = @embedFile("testdata/autoid/" ++ name ++ ".minimal.bin");
        var resolver = Mappings{ .items = &.{} };
        const result = try conversion.convert(complete, resolver.resolver());
        try std.testing.expectEqualSlices(u8, minimal, result.slice());
    }
}

const Sdk = struct {
    const root = @embedFile("testdata/fastdds_profile/ProfileSample.complete.bin");
    const minimal = @embedFile("testdata/fastdds_profile/ProfileSample.minimal.bin");
    const color = @embedFile("testdata/fastdds_profile/ProfileColor.complete.bin");
    const color_minimal = @embedFile("testdata/fastdds_profile/ProfileColor.minimal.bin");
    fn mapping(complete: []const u8, minimal_object: []const u8) conversion.Mapping {
        return .{ .complete = .{ .kind = xt.EK_COMPLETE, .hash = xt.typeHash(complete) }, .minimal = .{ .kind = xt.EK_MINIMAL, .hash = xt.typeHash(minimal_object) } };
    }
    fn pair(object: []const u8) xt.ParsedPair {
        return .{ .kind = object[4], .hash = xt.typeHash(object), .object = object };
    }
};

test "Complete conversion matches independent FastDDS default TypeObjects" {
    const mappings = [_]conversion.Mapping{ Sdk.mapping(Sdk.root, Sdk.minimal), Sdk.mapping(Sdk.color, Sdk.color_minimal) };
    var resolver = Mappings{ .items = &mappings };
    const result = try conversion.convert(Sdk.root, resolver.resolver());
    try std.testing.expectEqualSlices(u8, Sdk.minimal, result.slice());
    const color = try conversion.convert(Sdk.color, resolver.resolver());
    try std.testing.expectEqualSlices(u8, Sdk.color_minimal, color.slice());
    const mutable_complete = @embedFile("testdata/fastdds_profile/MutableProfileSample.complete.bin");
    const mutable_minimal = @embedFile("testdata/fastdds_profile/MutableProfileSample.minimal.bin");
    const mutable = try conversion.convert(mutable_complete, resolver.resolver());
    try std.testing.expectEqualSlices(u8, mutable_minimal, mutable.slice());
}

const Registry = struct {
    objects: std.AutoHashMapUnmanaged(xt.TypeIdRef, []u8) = .empty,
    fn contains(raw: *anyopaque, id: xt.TypeIdRef) bool {
        const self: *Registry = @ptrCast(@alignCast(raw));
        return self.objects.contains(id);
    }
    fn store(raw: *anyopaque, id: xt.TypeIdRef, bytes: []const u8) bool {
        const self: *Registry = @ptrCast(@alignCast(raw));
        if (self.objects.contains(id)) return false;
        const owned = std.testing.allocator.dupe(u8, bytes) catch unreachable;
        self.objects.put(std.testing.allocator, id, owned) catch unreachable;
        return true;
    }
    fn callbacks(self: *Registry) client.Registry {
        return .{ .context = self, .contains = contains, .store = store };
    }
    fn deinit(self: *Registry) void {
        var it = self.objects.valueIterator();
        while (it.next()) |object| std.testing.allocator.free(object.*);
        self.objects.deinit(std.testing.allocator);
    }
};

test "TypeLookup retains incomplete conversions and retries dependency mappings" {
    var state = client.Client{};
    defer state.deinit(std.testing.allocator);
    var registry = Registry{};
    defer registry.deinit();
    var reply = xt.ParsedReply{};
    reply.pairs[0] = Sdk.pair(Sdk.root);
    reply.count = 1;
    reply.mappings[0] = Sdk.mapping(Sdk.root, Sdk.minimal);
    reply.mapping_count = 1;
    const first = state.ingest(std.testing.allocator, &reply, registry.callbacks());
    try std.testing.expectEqual(@as(usize, 0), first.resolved);
    try std.testing.expectEqual(@as(usize, 1), first.missing_count);
    try std.testing.expectEqual(@as(usize, 1), state.pending.count());
    reply = .{};
    reply.pairs[0] = Sdk.pair(Sdk.color);
    reply.count = 1;
    // FastDDS omits mappings when the client requested a Complete ID.
    const second = state.ingest(std.testing.allocator, &reply, registry.callbacks());
    try std.testing.expectEqual(@as(usize, 2), second.resolved);
    try std.testing.expectEqual(@as(usize, 0), state.pending.count());
    try std.testing.expectEqualSlices(u8, Sdk.minimal, registry.objects.get(Sdk.mapping(Sdk.root, Sdk.minimal).minimal).?);
    try std.testing.expectEqual(@as(usize, 0), state.ingest(std.testing.allocator, &reply, registry.callbacks()).resolved);
}

test "TypeLookup rejects forged object hashes and mismatched minimal mappings" {
    var state = client.Client{};
    defer state.deinit(std.testing.allocator);
    var registry = Registry{};
    defer registry.deinit();
    var reply = xt.ParsedReply{};
    reply.pairs[0] = Sdk.pair(Sdk.color_minimal);
    reply.pairs[0].hash[0] ^= 1;
    reply.pairs[1] = Sdk.pair(Sdk.color);
    reply.count = 2;
    reply.mappings[0] = Sdk.mapping(Sdk.color, Sdk.color_minimal);
    reply.mappings[0].minimal.hash[0] ^= 1;
    reply.mapping_count = 1;
    const update = state.ingest(std.testing.allocator, &reply, registry.callbacks());
    try std.testing.expectEqual(@as(usize, 0), update.resolved);
    try std.testing.expectEqual(@as(usize, 0), registry.objects.count());
    reply = .{};
    reply.mappings[0] = Sdk.mapping(Sdk.color, Sdk.color_minimal);
    reply.mapping_count = 1;
    try std.testing.expectEqual(@as(usize, 1), state.ingest(std.testing.allocator, &reply, registry.callbacks()).resolved);
    try std.testing.expectEqual(@as(usize, 0), state.pending.count());
}

test "Complete conversion enforces enclosing DHEADER and sequence bounds" {
    var resolver = Mappings{ .items = &.{} };
    for (0..Sdk.color.len) |n| {
        try std.testing.expectError(error.InvalidTypeObject, conversion.convert(Sdk.color[0..n], resolver.resolver()));
    }
    var corrupt: [Sdk.color.len]u8 = Sdk.color.*;
    std.mem.writeInt(u32, corrupt[8..12], 1, .little);
    try std.testing.expectError(error.InvalidTypeObject, conversion.convert(&corrupt, resolver.resolver()));
}

test "TypeLookup parses complete objects and packed complete-to-minimal pairs" {
    const mapping = Sdk.mapping(Sdk.color, Sdk.color_minimal);
    const reply = xt.buildTypeLookupReplyWithMappings(.{ .encapsulation = .{ 0, 7, 0, 0 }, .request_id = .{0} ** 24 }, &.{.{ .hash = mapping.complete.hash, .kind = xt.EK_COMPLETE, .object = Sdk.color }}, &.{ mapping, Sdk.mapping(Sdk.root, Sdk.minimal) });
    const parsed = xt.parseTypeLookupReply(reply.slice()).?;
    try std.testing.expectEqual(@as(usize, 1), parsed.count);
    try std.testing.expectEqual(xt.EK_COMPLETE, parsed.pairs[0].kind);
    try std.testing.expectEqual(@as(usize, 2), parsed.mapping_count);
    try std.testing.expectEqualDeep(mapping, parsed.mappings[0]);
    try std.testing.expectEqualDeep(Sdk.mapping(Sdk.root, Sdk.minimal), parsed.mappings[1]);
    var broken = reply;
    // The types sequence begins at offset 60. Its own DHEADER must bound
    // objects even when the enclosing reply still contains enough bytes.
    std.mem.writeInt(u32, broken.bytes[56..60], 4, .little);
    try std.testing.expect(xt.parseTypeLookupReply(broken.slice()) == null);
}

test "FastDDS zero enum flags use final assignability with strict literals" {
    var writer = xt.parseMinimalEnum(Sdk.color_minimal).?;
    var reader = writer;
    reader.flags = xt.IS_FINAL;
    try std.testing.expect(xt.enumAssignableWithOptions(&reader, &writer, .{ .prevent_type_widening = true }));
    try std.testing.expect(xt.enumAssignableWithOptions(&writer, &reader, .{ .prevent_type_widening = true }));
    writer.count -= 1;
    try std.testing.expect(!xt.enumAssignableWithOptions(&reader, &writer, .{}));
    writer = reader;
    writer.flags = xt.IS_APPENDABLE;
    try std.testing.expect(!xt.enumAssignableWithOptions(&reader, &writer, .{}));
}

test "Complete enum conversion preserves default literal flags" {
    const Color = enum(u32) {
        RED,
        BLUE,
        pub const xtypes_default_literal = "BLUE";
    };
    try checkSet(struct { color: Color });
}

test "TypeLookup server retains complete identifier requests" {
    const mapping = Sdk.mapping(Sdk.color, Sdk.color_minimal);
    const request = xt.buildTypeLookupRequest(.{0} ** 24, "dds.builtin.TOS.test", &.{ mapping.complete, mapping.minimal });
    const parsed = xt.parseTypeLookupRequest(request.slice()).?;
    try std.testing.expectEqual(@as(usize, 2), parsed.id_count);
    try std.testing.expectEqualDeep(mapping.complete, parsed.ids[0]);
    try std.testing.expectEqualDeep(mapping.minimal, parsed.ids[1]);
}

test "FastDDS Complete reply allows outer alignment padding at the final DHEADER" {
    const payload = @embedFile("testdata/type_lookup/fastdds_complete_reply.bin");
    const parsed = xt.parseTypeLookupReply(payload).?;
    try std.testing.expectEqual(@as(usize, 1), parsed.count);
    try std.testing.expectEqual(@as(usize, 1), parsed.mapping_count);
    try std.testing.expectEqualSlices(u8, Sdk.root, parsed.pairs[0].object);
    try std.testing.expectEqualDeep(Sdk.mapping(Sdk.root, Sdk.minimal), parsed.mappings[0]);
    try std.testing.expect(xt.parseTypeLookupReply(payload[0 .. payload.len - 3]) == null);
}

test "FastDDS dependency padding is normalized and its absent mapping is derived" {
    const payload = @embedFile("testdata/type_lookup/fastdds_complete_dependency_reply.bin");
    const parsed = xt.parseTypeLookupReply(payload).?;
    try std.testing.expectEqual(@as(usize, 0), parsed.mapping_count);
    const pair = parsed.pairs[0];
    try std.testing.expect(!std.mem.eql(u8, &xt.typeHash(pair.object), &pair.hash));
    try std.testing.expectEqualSlices(u8, &pair.hash, &conversion.normalizedCompleteHash(pair.object).?);
    var state = client.Client{};
    defer state.deinit(std.testing.allocator);
    var registry = Registry{};
    defer registry.deinit();
    const update = state.ingest(std.testing.allocator, &parsed, registry.callbacks());
    try std.testing.expectEqual(@as(usize, 1), update.resolved);
    try std.testing.expectEqualSlices(u8, Sdk.color_minimal, registry.objects.get(Sdk.mapping(Sdk.color, Sdk.color_minimal).minimal).?);
    var bad = parsed;
    bad.pairs[0].hash[0] ^= 1;
    try std.testing.expectEqual(@as(usize, 0), state.ingest(std.testing.allocator, &bad, registry.callbacks()).resolved);
}
