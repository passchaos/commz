//! DDS-Security 1.1 data tags: (name, value) pairs attached to endpoints and
//! carried in SEDP through PID_DATA_TAGS.

const std = @import("std");
const cdr = @import("../cdr.zig");

/// Upper bound on the tags carried by one endpoint. The DDS Security
/// specification does not impose a limit; this bounds the borrowed decode
/// view while staying well above practical permission rule sizes.
pub const MAX_TAGS: usize = 64;

pub const Tag = struct {
    name: []const u8 = "",
    value: []const u8 = "",
};

pub const Owned = struct {
    tags: []Tag = &.{},
    names: [][]u8 = &.{},
    values: [][]u8 = &.{},

    pub fn init(gpa: std.mem.Allocator, tags: []const Tag) !Owned {
        if (tags.len == 0) return .{};
        if (tags.len > MAX_TAGS) return error.TooManyParameters;
        var owned = Owned{};
        errdefer owned.deinit(gpa);
        owned.tags = try gpa.alloc(Tag, tags.len);
        owned.names = try gpa.alloc([]u8, tags.len);
        owned.values = try gpa.alloc([]u8, tags.len);
        for (owned.names) |*name| name.* = &.{};
        for (owned.values) |*value| value.* = &.{};
        for (tags, 0..) |tag, index| {
            owned.names[index] = try gpa.dupe(u8, tag.name);
            owned.values[index] = try gpa.dupe(u8, tag.value);
            owned.tags[index] = .{
                .name = owned.names[index],
                .value = owned.values[index],
            };
        }
        return owned;
    }

    pub fn deinit(self: *Owned, gpa: std.mem.Allocator) void {
        for (self.names) |name| if (name.len != 0) gpa.free(name);
        for (self.values) |value| if (value.len != 0) gpa.free(value);
        if (self.names.len != 0) gpa.free(self.names);
        if (self.values.len != 0) gpa.free(self.values);
        if (self.tags.len != 0) gpa.free(self.tags);
        self.* = .{};
    }

    pub fn slice(self: *const Owned) []const Tag {
        return self.tags;
    }
};

pub const View = struct {
    tags: [MAX_TAGS]Tag = undefined,
    count: usize = 0,

    pub fn slice(self: *const View) []const Tag {
        return self.tags[0..self.count];
    }
};

pub fn encode(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    tags: []const Tag,
    endian: cdr.Endian,
) cdr.Error!void {
    if (tags.len > std.math.maxInt(u32)) return error.Overflow;
    var enc = cdr.Encoder.init(gpa, buf, endian);
    try enc.writeU32(@intCast(tags.len));
    for (tags) |tag| {
        try enc.writeString(tag.name);
        try enc.writeString(tag.value);
    }
}

pub fn decode(data: []const u8, endian: cdr.Endian) cdr.Error!View {
    var dec = cdr.Decoder.init(data, endian);
    const count = try dec.readU32();
    if (count > MAX_TAGS) return error.Overflow;
    var out = View{};
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        out.tags[index] = .{
            .name = try dec.readString(),
            .value = try dec.readString(),
        };
    }
    out.count = count;
    return out;
}

pub fn tagsEqual(a: Tag, b: Tag) bool {
    return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.value, b.value);
}

pub fn contains(haystack: []const Tag, needle: Tag) bool {
    for (haystack) |tag| {
        if (tagsEqual(tag, needle)) return true;
    }
    return false;
}

/// Allow-rule semantics: the endpoint tag set is contained in the rule set
/// (DDS Security 1.1 9.4.1.3.2.3.1.5). An untagged endpoint matches any rule
/// that lists tags.
pub fn isSubset(endpoint: []const Tag, rule: []const Tag) bool {
    if (endpoint.len > rule.len) return false;
    for (endpoint) |tag| {
        if (!contains(rule, tag)) return false;
    }
    return true;
}

/// Deny-rule semantics: the endpoint uses at least one listed tag.
pub fn intersectsAny(endpoint: []const Tag, rule: []const Tag) bool {
    for (endpoint) |tag| {
        if (contains(rule, tag)) return true;
    }
    return false;
}

const testing = std.testing;

test "data tags encode and decode" {
    const allocator = testing.allocator;
    const tags = [_]Tag{
        .{ .name = "classification", .value = "secret" },
        .{ .name = "region", .value = "eu" },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try encode(allocator, &buf, &tags, .little);
    const view = try decode(buf.items, .little);
    try testing.expectEqual(@as(usize, 2), view.count);
    try testing.expect(tagsEqual(tags[0], view.tags[0]));
    try testing.expect(tagsEqual(tags[1], view.tags[1]));
}

test "data tag subset and intersection rules" {
    const a = Tag{ .name = "a", .value = "1" };
    const b = Tag{ .name = "b", .value = "2" };
    const c = Tag{ .name = "c", .value = "3" };
    const rule = [_]Tag{ a, b };
    try testing.expect(isSubset(&.{}, &rule));
    try testing.expect(isSubset(&.{a}, &rule));
    try testing.expect(isSubset(&.{ a, b }, &rule));
    try testing.expect(!isSubset(&.{c}, &rule));
    try testing.expect(!isSubset(&.{ a, b, c }, &rule));
    try testing.expect(!isSubset(&.{a}, &.{}));
    try testing.expect(!intersectsAny(&.{c}, &rule));
    try testing.expect(intersectsAny(&.{ a, c }, &rule));
}

test "fuzz: random data tag payloads do not panic" {
    var prng = std.Random.DefaultPrng.init(0x74616773);
    const random = prng.random();
    var buf: [256]u8 = undefined;
    var iter: usize = 0;
    while (iter < 5000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        _ = decode(buf[0..len], .little) catch {};
        _ = decode(buf[0..len], .big) catch {};
    }
}
