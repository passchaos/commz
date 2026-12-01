const std = @import("std");
const ddsz = @import("ddsz");
const cdr = ddsz.cdr;
const dyn = ddsz.dds.dynamic_data;
const Color = enum(u32) { RED, GREEN, BLUE };
const Attrs = ddsz.Map(cdr.Str, u32, 0);
const Sample = struct { id: u32, colors: []const Color, attrs: Attrs, tail: u32 };

fn matched(a: *ddsz.Participant, b: *ddsz.Participant, writer: *ddsz.dds.participant.LocalWriter, reader: *ddsz.dds.participant.LocalReader) !void {
    const deadline = ddsz.rtps.types.monotonicNanos() + 3000 * std.time.ns_per_ms;
    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        try a.step(2);
        try b.step(2);
        if (writer.matched.items.len != 0 and reader.matched.items.len != 0) return;
    }
    return error.MatchTimeout;
}
fn pump(a: *ddsz.Participant, b: *ddsz.Participant) !void {
    const deadline = ddsz.rtps.types.monotonicNanos() + 100 * std.time.ns_per_ms;
    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        try a.step(2);
        try b.step(2);
    }
}

test "Fast-CDR profile reaches typed filters queries and keyed sample caches" {
    const gpa = std.testing.allocator;
    var a = try ddsz.Participant.init(gpa, .{ .domain_id = 183, .announce_interval_ms = 50 });
    defer a.deinit();
    var b = try ddsz.Participant.init(gpa, .{ .domain_id = 183, .announce_interval_ms = 50 });
    defer b.deinit();
    const topic = try b.createTopic("ddsz/profile_test", "ProfileTest", .{});
    const cft = try b.createContentFilteredTopic("ddsz/profile_filter", topic, "id = %0", &.{"42"});
    var writer = try ddsz.TypedWriter(Sample).initWithKeyFields(&a, "ddsz/profile_test", "ProfileTest", .{ .with_key = true, .collection_profile = .fast_cdr_2, .qos = .{ .data_representation = 2, .reliability = .{ .kind = .reliable } } }, &.{"id"});
    defer writer.deinit();
    var reader = try ddsz.TypedReader(Sample).initOnContentFilteredTopicWithKeyFields(&b, cft, .{ .collection_profile = .fast_cdr_2, .qos = .{ .data_representation = 2, .reliability = .{ .kind = .reliable } } }, &.{"id"});
    defer reader.deinit();
    try matched(&a, &b, writer.local, reader.local);
    var entries = [_]Attrs.Entry{.{ .key = .{ .value = "alpha" }, .value = 1 }};
    const value = Sample{ .id = 42, .colors = &.{ .RED, .BLUE }, .attrs = .{ .entries = &entries }, .tail = 99 };
    var query = try reader.createQueryCondition("tail = 99");
    defer query.deinit();
    try writer.write(value);
    try pump(&a, &b);
    const raw = reader.local.read(gpa) orelse return error.MissingProfileSample;
    defer gpa.free(raw.payload);
    try std.testing.expect(query.compiled.matchesPayload(raw.payload));
    const result = (try reader.takeAlloc(gpa)) orelse return error.MissingProfileSample;
    defer cdr.freeDecoded(Sample, &result, gpa);
    try std.testing.expectEqual(@as(usize, 2), result.colors.len);
    try std.testing.expectEqualStrings("alpha", result.attrs.entries[0].key.value);
    const key = (try reader.getKeyValue(try reader.lookupInstance(value))) orelse return error.MissingProfileKey;
    defer cdr.freeDecoded(Sample, &key, gpa);
    try std.testing.expectEqual(@as(u32, 42), key.id);
    try cft.setExpressionParameters(&.{"43"});
    try writer.write(value);
    try pump(&a, &b);
    try std.testing.expect((try reader.takeAlloc(gpa)) == null);
}

test "Fast-CDR profile reaches dynamic filters queries and keyed sample caches" {
    const gpa = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(gpa);
    defer builder.deinit();
    const color = try builder.enumType("Color", &.{ .{ .name = "RED", .value = 0 }, .{ .name = "BLUE", .value = 2 } });
    const typ = try builder.structType("DynamicProfileTest", &.{
        .{ .name = "id", .type = &dyn.uint32_type, .key = true },
        .{ .name = "colors", .type = try builder.sequenceType(color, 0) },
        .{ .name = "attrs", .type = try builder.mapType(&dyn.string_type, &dyn.uint32_type, 0) },
        .{ .name = "tail", .type = &dyn.uint32_type },
    });
    var a = try ddsz.Participant.init(gpa, .{ .domain_id = 184, .announce_interval_ms = 50 });
    defer a.deinit();
    var b = try ddsz.Participant.init(gpa, .{ .domain_id = 184, .announce_interval_ms = 50 });
    defer b.deinit();
    const topic = try b.createTopic("ddsz/dynamic_profile_test", "DynamicProfileTest", .{});
    const cft = try b.createContentFilteredTopic("ddsz/dynamic_profile_filter", topic, "id = %0", &.{"42"});
    var writer = try ddsz.DynamicWriter.init(&a, "ddsz/dynamic_profile_test", "DynamicProfileTest", typ, .{ .collection_profile = .fast_cdr_2, .qos = .{ .data_representation = 2, .reliability = .{ .kind = .reliable } } });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.initOnContentFilteredTopic(&b, cft, typ, .{ .collection_profile = .fast_cdr_2, .qos = .{ .data_representation = 2, .reliability = .{ .kind = .reliable } } });
    defer reader.deinit();
    try matched(&a, &b, writer.local, reader.local);
    const fields = [_]dyn.Value{ .{ .uint = 42 }, .{ .sequence = &.{ .{ .enum_value = 0 }, .{ .enum_value = 2 } } }, .{ .map_value = &.{.{ .key = .{ .string = "alpha" }, .value = .{ .uint = 1 } }} }, .{ .uint = 99 } };
    const value = dyn.Value{ .struct_value = &fields };
    var query = try dyn.QueryCondition.init(&reader, gpa, "tail = 99");
    defer query.deinit();
    try writer.write(value);
    try pump(&a, &b);
    var result = (try reader.takeWithCondition(gpa, &query)) orelse return error.MissingDynamicProfileSample;
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.field("colors").?.sequence.len);
    var key = (try reader.getKeyValue(try reader.lookupInstance(value))) orelse return error.MissingDynamicProfileKey;
    defer key.deinit();
    try std.testing.expectEqual(@as(u64, 42), key.field("id").?.uint);
    try cft.setExpressionParameters(&.{"43"});
    try writer.write(value);
    try pump(&a, &b);
    try std.testing.expect((try reader.take(gpa)) == null);
}
