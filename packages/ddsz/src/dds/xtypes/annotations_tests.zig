const std = @import("std");
const xt = @import("../xtypes.zig");
const conversion = @import("complete_to_minimal.zig");
const annotations = @import("annotations.zig");
const wire = @import("wire.zig");
const client = @import("type_lookup_client.zig");
fn fixture(comptime name: []const u8) @TypeOf(@embedFile("testdata/annotations/" ++ name ++ ".bin")) {
    return @embedFile("testdata/annotations/" ++ name ++ ".bin");
}
fn enumMapping(_: *anyopaque, id: xt.TypeIdRef) ?xt.TypeIdRef {
    if (std.mem.eql(u8, &id.hash, &xt.typeHash(fixture("Level.complete")))) return .{ .hash = xt.typeHash(fixture("Level.minimal")) };
    return null;
}

test "annotation literal values match SDK scalar enum and string oracles" {
    inline for (.{ "enabled", "octet", "i8", "u8", "i16", "u16", "i32", "u32", "i64", "u64", "f32", "f64", "f128", "char", "wchar", "label", "wide", "level" }) |name| {
        const bytes = fixture("value-" ++ name);
        var cursor = wire.Cursor{ .data = bytes, .end = bytes.len };
        var output = wire.Writer{};
        try annotations.value(&cursor, &output);
        try std.testing.expectEqual(bytes.len, cursor.pos);
        try std.testing.expectEqualSlices(u8, bytes, output.out.slice());
        for (0..bytes.len) |n| {
            cursor = .{ .data = bytes[0..n], .end = n };
            try std.testing.expectError(error.InvalidTypeObject, annotations.value(&cursor, null));
        }
    }
}

test "annotation TypeObject projection and canonical hashes match SDK" {
    var context: u8 = 0;
    inline for (.{ "Limits", "Annotated", "Count", "Choice", "Level" }) |name| {
        const complete = fixture(name ++ ".complete");
        const minimal = fixture(name ++ ".minimal");
        const result = try conversion.convert(complete, .{ .context = &context, .lookup = enumMapping });
        try std.testing.expectEqualSlices(u8, minimal, result.slice());
        var copy: [complete.len]u8 = undefined;
        var refs = conversion.References{};
        try conversion.canonicalize(complete, &copy, &refs);
        try std.testing.expectEqualSlices(u8, complete, &copy);
        try std.testing.expectEqualSlices(u8, &xt.typeHash(complete), &conversion.normalizedCompleteHash(complete).?);
        const min_result = try conversion.convert(minimal, .{ .context = &context, .lookup = enumMapping });
        try std.testing.expectEqualSlices(u8, minimal, min_result.slice());
    }
}

test "applied annotation boundaries reject invalid optional flags and truncation" {
    const bytes = fixture("Annotated.complete");
    var context: u8 = 0;
    for (0..bytes.len) |n| {
        try std.testing.expectError(error.InvalidTypeObject, conversion.convert(bytes[0..n], .{ .context = &context, .lookup = enumMapping }));
    }
    var bad = bytes.*;
    // CompleteStructHeader: base TK_NONE, then builtin annotation presence.
    bad[13] = 2;
    try std.testing.expectError(error.InvalidTypeObject, conversion.convert(&bad, .{ .context = &context, .lookup = enumMapping }));
    var boolean = fixture("value-enabled").*;
    boolean[1] = 2;
    var cursor = wire.Cursor{ .data = &boolean, .end = boolean.len };
    try std.testing.expectError(error.InvalidTypeObject, annotations.value(&cursor, null));
}

const Registry = struct {
    values: std.AutoHashMapUnmanaged(xt.TypeIdRef, []u8) = .empty,
    fn contains(raw: *anyopaque, id: xt.TypeIdRef) bool {
        const self: *Registry = @ptrCast(@alignCast(raw));
        return self.values.contains(id);
    }
    fn store(raw: *anyopaque, id: xt.TypeIdRef, bytes: []const u8) bool {
        const self: *Registry = @ptrCast(@alignCast(raw));
        if (self.values.contains(id)) return false;
        const owned = std.testing.allocator.dupe(u8, bytes) catch unreachable;
        self.values.put(std.testing.allocator, id, owned) catch unreachable;
        return true;
    }
    fn callbacks(self: *Registry) client.Registry {
        return .{ .context = self, .contains = contains, .store = store };
    }
    fn deinit(self: *Registry) void {
        var values = self.values.valueIterator();
        while (values.next()) |v| std.testing.allocator.free(v.*);
        self.values.deinit(std.testing.allocator);
    }
};
fn pair(comptime name: []const u8) xt.ParsedPair {
    const object = fixture(name ++ ".complete");
    return .{ .kind = xt.EK_COMPLETE, .hash = xt.typeHash(object), .object = object };
}

test "TypeLookup resolves annotation definitions after their enum dependency" {
    var state = client.Client{};
    defer state.deinit(std.testing.allocator);
    var registry = Registry{};
    defer registry.deinit();
    var reply = xt.ParsedReply{};
    reply.pairs[0] = pair("Limits");
    reply.count = 1;
    reply.mappings[0] = .{ .complete = .{ .kind = xt.EK_COMPLETE, .hash = reply.pairs[0].hash }, .minimal = .{ .hash = xt.typeHash(fixture("Limits.minimal")) } };
    reply.mapping_count = 1;
    try std.testing.expectEqual(@as(usize, 0), state.ingest(std.testing.allocator, &reply, registry.callbacks()).resolved);
    reply = .{};
    reply.pairs[0] = pair("Level");
    reply.count = 1;
    try std.testing.expectEqual(@as(usize, 2), state.ingest(std.testing.allocator, &reply, registry.callbacks()).resolved);
    try std.testing.expectEqualSlices(u8, fixture("Limits.minimal"), registry.values.get(.{ .hash = xt.typeHash(fixture("Limits.minimal")) }).?);
}

test "TypeLookup normalizes nonzero padding in applied annotations" {
    const original = fixture("Annotated.complete");
    var dirty = original.*;
    dirty[14] = 0xa5;
    dirty[15] = 0x5a;
    try std.testing.expect(!std.mem.eql(u8, &xt.typeHash(original), &xt.typeHash(&dirty)));
    try std.testing.expectEqualSlices(u8, &xt.typeHash(original), &conversion.normalizedTypeObjectHash(&dirty).?);
    var state = client.Client{};
    defer state.deinit(std.testing.allocator);
    var registry = Registry{};
    defer registry.deinit();
    var reply = xt.ParsedReply{};
    reply.pairs[0] = pair("Annotated");
    reply.pairs[0].object = &dirty;
    reply.count = 1;
    try std.testing.expectEqual(@as(usize, 1), state.ingest(std.testing.allocator, &reply, registry.callbacks()).resolved);
    try std.testing.expectEqualSlices(u8, fixture("Annotated.minimal"), registry.values.get(.{ .hash = xt.typeHash(fixture("Annotated.minimal")) }).?);
}
