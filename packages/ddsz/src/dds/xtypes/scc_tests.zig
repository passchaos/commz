const std = @import("std");
const xt = @import("../xtypes.zig");
const component = @import("scc.zig");
const client = @import("type_lookup_client.zig");
const conversion = @import("complete_to_minimal.zig");
const Model = struct {
    const A = xt.AppendableNamed(struct { value: u32, peers: []const B }, "scc::A");
    const B = xt.AppendableNamed(struct { value: u16, peers: []const A }, "scc::B");
    const Node = xt.AppendableNamed(struct { value: u32, peers: []const Node }, "scc::Node");
};
fn fixture(comptime name: []const u8) @TypeOf(@embedFile("testdata/scc/" ++ name ++ ".bin")) {
    return @embedFile("testdata/scc/" ++ name ++ ".bin");
}

test "SCC TypeObjects and sequence hashes match the independent SDK" {
    inline for (.{ .{ Model.Node, "scc::Node", "1" }, .{ Model.A, "scc::A", "2" } }) |example| {
        const set = xt.buildTypeSet(example[0], &.{}, example[1]).?;
        try std.testing.expectEqualSlices(u8, fixture(example[2] ++ ".minimal.1"), set.rootMinimal());
        try std.testing.expectEqualSlices(u8, fixture(example[2] ++ ".complete.1"), set.rootComplete());
        try std.testing.expectEqualSlices(u8, fixture(example[2] ++ ".minimal.hash"), &set.rootHash());
        try std.testing.expectEqualSlices(u8, fixture(example[2] ++ ".complete.hash"), &set.rootCompleteHash());
        const info = xt.parseTypeInformation(xt.typeInformationSet(&set).slice()).?;
        try std.testing.expectEqual(@as(i32, 1), info.minimal.scc.index);
    }
}

test "SCC canonical inspection finds only identifier hash fields" {
    const object = fixture("2.complete.1");
    var canonical: [object.len]u8 = undefined;
    var refs = conversion.References{};
    try conversion.canonicalize(object, &canonical, &refs);
    try std.testing.expectEqualSlices(u8, object, &canonical);
    try std.testing.expectEqualStrings("scc::A", refs.type_name);
    try std.testing.expectEqual(@as(usize, 1), refs.count);
    try std.testing.expectEqual(@as(i32, 2), refs.items[0].id.scc_index);
    @memset(canonical[refs.items[0].hash_offset..][0..14], 0);
    var other: [fixture("2.complete.2").len]u8 = undefined;
    try conversion.canonicalize(fixture("2.complete.2"), &other, &refs);
    @memset(other[refs.items[0].hash_offset..][0..14], 0);
    try std.testing.expectEqualSlices(u8, fixture("2.complete.hash"), &xt.sccHashObjects(&.{ &canonical, &other }));
}

fn id(comptime count: []const u8, comptime kind: []const u8, index: i32) xt.TypeIdRef {
    return .{ .kind = if (std.mem.eql(u8, kind, "complete")) xt.EK_COMPLETE else xt.EK_MINIMAL, .hash = fixture(count ++ "." ++ kind ++ ".hash")[0..14].*, .scc_length = if (std.mem.eql(u8, count, "1")) 1 else 2, .scc_index = index };
}
fn absent(_: *anyopaque, _: xt.TypeIdRef) ?xt.TypeIdRef {
    return null;
}

test "SCC projection verifies complete and minimal component hashes" {
    var context: u8 = 0;
    const objects = [_][]const u8{ fixture("2.complete.1"), fixture("2.complete.2") };
    var result = try component.convert(std.testing.allocator, id("2", "complete", 1), &objects, &.{ null, null }, .{ .context = &context, .lookup = absent });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, fixture("2.minimal.1"), result.objects[0]);
    try std.testing.expectEqualSlices(u8, fixture("2.minimal.2"), result.objects[1]);
    var wrong = id("2", "minimal", 1);
    wrong.hash[0] ^= 1;
    try std.testing.expectError(error.InvalidMapping, component.convert(std.testing.allocator, id("2", "complete", 1), &objects, &.{ wrong, null }, .{ .context = &context, .lookup = absent }));
    var corrupt = fixture("2.complete.2").*;
    corrupt[6] ^= 1;
    try std.testing.expectError(error.InvalidComponent, component.verify(std.testing.allocator, id("2", "complete", 1), &.{ objects[0], &corrupt }));
    try std.testing.expectError(error.InvalidComponent, component.verify(std.testing.allocator, id("2", "complete", 1), objects[0..1]));
}

const Registry = struct {
    objects: std.AutoHashMapUnmanaged(xt.TypeIdRef, []u8) = .empty,
    fn contains(raw: *anyopaque, key: xt.TypeIdRef) bool {
        const self: *Registry = @ptrCast(@alignCast(raw));
        return self.objects.contains(key);
    }
    fn store(raw: *anyopaque, key: xt.TypeIdRef, object: []const u8) bool {
        const self: *Registry = @ptrCast(@alignCast(raw));
        if (self.objects.contains(key)) return false;
        const copy = std.testing.allocator.dupe(u8, object) catch unreachable;
        self.objects.put(std.testing.allocator, key, copy) catch unreachable;
        return true;
    }
    fn batch(raw: *anyopaque, keys: []const xt.TypeIdRef, objects: []const []const u8) usize {
        var added: usize = 0;
        for (keys, objects) |key, object| if (store(raw, key, object)) {
            added += 1;
        };
        return added;
    }
    fn callbacks(self: *Registry) client.Registry {
        return .{ .context = self, .contains = contains, .store = store, .store_component = batch };
    }
    fn deinit(self: *Registry) void {
        var it = self.objects.valueIterator();
        while (it.next()) |value| std.testing.allocator.free(value.*);
        self.objects.deinit(std.testing.allocator);
    }
};
fn pair(comptime count: []const u8, comptime kind: []const u8, comptime index: usize) xt.ParsedPair {
    const key = id(count, kind, index);
    return .{ .kind = key.kind, .hash = key.hash, .scc_length = key.scc_length, .scc_index = key.scc_index, .object = fixture(count ++ "." ++ kind ++ "." ++ (if (index == 1) "1" else "2")) };
}

test "SCC client waits for every member before publishing projected objects" {
    var state = client.Client{};
    defer state.deinit(std.testing.allocator);
    var registry = Registry{};
    defer registry.deinit();
    var reply = xt.ParsedReply{};
    reply.pairs[0] = pair("2", "complete", 2);
    reply.count = 1;
    const first = state.ingest(std.testing.allocator, &reply, registry.callbacks());
    try std.testing.expectEqual(@as(usize, 0), first.resolved);
    try std.testing.expectEqual(@as(usize, 0), registry.objects.count());
    try std.testing.expectEqualDeep(id("2", "complete", 1), first.missing[0]);
    reply.pairs[0] = pair("2", "complete", 1);
    const second = state.ingest(std.testing.allocator, &reply, registry.callbacks());
    try std.testing.expectEqual(@as(usize, 2), second.resolved);
    try std.testing.expectEqual(@as(usize, 0), state.pending.count());
    try std.testing.expectEqualSlices(u8, fixture("2.minimal.2"), registry.objects.get(id("2", "minimal", 2)).?);
}

test "SCC client discards a corrupt component and accepts a later valid reply" {
    var state = client.Client{};
    defer state.deinit(std.testing.allocator);
    var registry = Registry{};
    defer registry.deinit();
    var bad = fixture("2.complete.1").*;
    bad[6] ^= 1;
    var reply = xt.ParsedReply{};
    reply.pairs[0] = pair("2", "complete", 1);
    reply.pairs[0].object = &bad;
    reply.pairs[1] = pair("2", "complete", 2);
    reply.count = 2;
    try std.testing.expectEqual(@as(usize, 0), state.ingest(std.testing.allocator, &reply, registry.callbacks()).resolved);
    try std.testing.expectEqual(@as(usize, 0), registry.objects.count());
    try std.testing.expectEqual(@as(usize, 0), state.pending.count());
    reply.pairs[0] = pair("2", "complete", 1);
    try std.testing.expectEqual(@as(usize, 2), state.ingest(std.testing.allocator, &reply, registry.callbacks()).resolved);
}

fn lookupMember(_: *anyopaque, hash: [14]u8, length: i32, index: i32) ?[]const u8 {
    if (length != 2 or !std.mem.eql(u8, &hash, fixture("2.minimal.hash"))) return null;
    return switch (index) {
        1 => fixture("2.minimal.1"),
        2 => fixture("2.minimal.2"),
        else => null,
    };
}

test "SCC member identity includes its index when matching nested types" {
    var reader = xt.StructInfo{ .flags = xt.IS_FINAL, .count = 1, .node_count = 1 };
    reader.members[0] = .{ .id = 0, .flags = xt.TRY_CONSTRUCT1, .type_node = 0 };
    reader.nodes[0] = .{ .kind = xt.TI_STRONGLY_CONNECTED_COMPONENT, .hash = id("2", "minimal", 1).hash, .scc_length = 2, .scc_index = 1 };
    var writer = reader;
    writer.nodes[0].scc_index = 2;
    var context: u8 = 0;
    // Member one contains uint32; member two contains uint16. Sharing a
    // component hash cannot make these different member types identical.
    try std.testing.expect(!xt.assignableWithResolver(&reader, &writer, .{ .prevent_type_widening = true }, .{ .ctx = &context, .lookup = lookupMember }));
}

test "SCC sequence hashing includes alignment between unaligned members" {
    const first = fixture("unaligned.complete.1");
    const second = fixture("unaligned.complete.2");
    try std.testing.expect(first.len % 4 != 0);
    var id_ref = xt.TypeIdRef{ .kind = xt.EK_COMPLETE, .hash = fixture("unaligned.complete.hash")[0..14].*, .scc_length = 2, .scc_index = 1 };
    try component.verify(std.testing.allocator, id_ref, &.{ first, second });
    // Omitting member padding would produce a different component identity.
    id_ref.hash[0] ^= 1;
    try std.testing.expectError(error.InvalidComponent, component.verify(std.testing.allocator, id_ref, &.{ first, second }));
}
