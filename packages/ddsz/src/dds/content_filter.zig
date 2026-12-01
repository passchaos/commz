//! ContentFilterProperty (DDSI-RTPS 2.5 §9.6.2.2.5).
//!
//! A content-filtered reader advertises the SQL expression and parameters it
//! applies. Writers may use the filter signature to tag samples with
//! PID_CONTENT_FILTER_INFO so the reader can reuse the writer's evaluation.

const std = @import("std");
const cdr = @import("../cdr.zig");

/// Maximum expression parameters kept in a decoded property.
pub const MAX_PARAMETERS: usize = 16;

pub const Property = struct {
    content_filtered_topic_name: []const u8 = "",
    related_topic_name: []const u8 = "",
    filter_class_name: []const u8 = "",
    filter_expression: []const u8 = "",
    expression_parameters: []const []const u8 = &.{},
};

pub const View = struct {
    content_filtered_topic_name: []const u8 = "",
    related_topic_name: []const u8 = "",
    filter_class_name: []const u8 = "",
    filter_expression: []const u8 = "",
    parameters: [MAX_PARAMETERS][]const u8 = undefined,
    parameter_count: usize = 0,

    pub fn parameterSlice(self: *const View) []const []const u8 {
        return self.parameters[0..self.parameter_count];
    }

    pub fn property(self: *const View) Property {
        return .{
            .content_filtered_topic_name = self.content_filtered_topic_name,
            .related_topic_name = self.related_topic_name,
            .filter_class_name = self.filter_class_name,
            .filter_expression = self.filter_expression,
            .expression_parameters = self.parameterSlice(),
        };
    }
};

/// Owned copy of a ContentFilterProperty.
pub const Owned = struct {
    content_filtered_topic_name: []u8 = &.{},
    related_topic_name: []u8 = &.{},
    filter_class_name: []u8 = &.{},
    filter_expression: []u8 = &.{},
    parameters: [][]u8 = &.{},

    pub fn init(gpa: std.mem.Allocator, prop: Property) cdr.Error!Owned {
        var owned = Owned{};
        errdefer owned.deinit(gpa);
        owned.content_filtered_topic_name = try gpa.dupe(u8, prop.content_filtered_topic_name);
        owned.related_topic_name = try gpa.dupe(u8, prop.related_topic_name);
        owned.filter_class_name = try gpa.dupe(u8, prop.filter_class_name);
        owned.filter_expression = try gpa.dupe(u8, prop.filter_expression);
        if (prop.expression_parameters.len != 0) {
            owned.parameters = try gpa.alloc([]u8, prop.expression_parameters.len);
            for (prop.expression_parameters, 0..) |parameter, i| {
                owned.parameters[i] = try gpa.dupe(u8, parameter);
            }
        }
        return owned;
    }

    pub fn deinit(self: *Owned, gpa: std.mem.Allocator) void {
        if (self.content_filtered_topic_name.len != 0) gpa.free(self.content_filtered_topic_name);
        if (self.related_topic_name.len != 0) gpa.free(self.related_topic_name);
        if (self.filter_class_name.len != 0) gpa.free(self.filter_class_name);
        if (self.filter_expression.len != 0) gpa.free(self.filter_expression);
        for (self.parameters) |parameter| gpa.free(parameter);
        if (self.parameters.len != 0) gpa.free(self.parameters);
        self.* = .{};
    }

    pub fn view(self: *const Owned) Property {
        return .{
            .content_filtered_topic_name = self.content_filtered_topic_name,
            .related_topic_name = self.related_topic_name,
            .filter_class_name = self.filter_class_name,
            .filter_expression = self.filter_expression,
            .expression_parameters = self.parameters,
        };
    }
};

/// Encode the CDR value carried by PID_CONTENT_FILTER_PROPERTY.
pub fn encode(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    prop: Property,
    endian: cdr.Endian,
) cdr.Error!void {
    var enc = cdr.Encoder.init(gpa, buf, endian);
    try enc.writeString(prop.content_filtered_topic_name);
    try enc.writeString(prop.related_topic_name);
    try enc.writeString(prop.filter_class_name);
    try enc.writeString(prop.filter_expression);
    if (prop.expression_parameters.len > std.math.maxInt(u32)) return error.Overflow;
    try enc.writeU32(@intCast(prop.expression_parameters.len));
    for (prop.expression_parameters) |parameter| try enc.writeString(parameter);
}

/// Decode a PID_CONTENT_FILTER_PROPERTY value. Slices borrow `data`.
pub fn decode(data: []const u8, endian: cdr.Endian) cdr.Error!View {
    var dec = cdr.Decoder.init(data, endian);
    var out = View{};
    out.content_filtered_topic_name = try dec.readString();
    out.related_topic_name = try dec.readString();
    out.filter_class_name = try dec.readString();
    out.filter_expression = try dec.readString();
    const count = try dec.readU32();
    if (count > MAX_PARAMETERS) return error.Overflow;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        out.parameters[i] = try dec.readString();
    }
    out.parameter_count = count;
    return out;
}

/// Filter signature from DDSI-RTPS 2.5 §9.6.4.1: MD5 over the NUL-terminated
/// topic names, class, expression and every expression parameter.
pub fn signature(prop: Property) [16]u8 {
    var md5 = std.crypto.hash.Md5.init(.{});
    md5.update(prop.content_filtered_topic_name);
    md5.update(&.{0});
    md5.update(prop.related_topic_name);
    md5.update(&.{0});
    md5.update(prop.filter_class_name);
    md5.update(&.{0});
    md5.update(prop.filter_expression);
    md5.update(&.{0});
    for (prop.expression_parameters) |parameter| {
        md5.update(parameter);
        md5.update(&.{0});
    }
    var out: [16]u8 = undefined;
    md5.final(&out);
    return out;
}

const testing = std.testing;

test "content filter property round trip" {
    const prop = Property{
        .content_filtered_topic_name = "cft",
        .related_topic_name = "topic",
        .filter_class_name = "DDSSQL",
        .filter_expression = "x > %0",
        .expression_parameters = &.{"5"},
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try encode(testing.allocator, &buf, prop, .little);
    const view = try decode(buf.items, .little);
    try testing.expectEqualStrings("cft", view.content_filtered_topic_name);
    try testing.expectEqualStrings("topic", view.related_topic_name);
    try testing.expectEqualStrings("DDSSQL", view.filter_class_name);
    try testing.expectEqualStrings("x > %0", view.filter_expression);
    try testing.expectEqual(@as(usize, 1), view.parameter_count);
    try testing.expectEqualStrings("5", view.parameters[0]);
}

test "content filter signature matches the RTPS md5 construction" {
    const prop = Property{
        .content_filtered_topic_name = "cft",
        .related_topic_name = "topic",
        .filter_class_name = "DDSSQL",
        .filter_expression = "x > %0",
        .expression_parameters = &.{"5"},
    };
    const sig = signature(prop);
    try testing.expectEqualSlices(u8, &.{
        0xd6, 0xac, 0x48, 0xac, 0x51, 0x96, 0x8c, 0xc3,
        0x99, 0x19, 0xf1, 0xba, 0xfe, 0x07, 0x80, 0x6c,
    }, &sig);
}

test "content filter owned copy" {
    const prop = Property{
        .content_filtered_topic_name = "cft",
        .related_topic_name = "topic",
        .filter_class_name = "DDSSQL",
        .filter_expression = "a = %0",
        .expression_parameters = &.{ "1", "2" },
    };
    var owned = try Owned.init(testing.allocator, prop);
    defer owned.deinit(testing.allocator);
    const view = owned.view();
    try testing.expectEqualStrings("a = %0", view.filter_expression);
    try testing.expectEqual(@as(usize, 2), view.expression_parameters.len);
    try testing.expectEqualStrings("2", view.expression_parameters[1]);
}

/// Decoded PID_CONTENT_FILTER_INFO value. Bitmaps and signatures borrow from
/// the inline QoS payload.
pub const FilterInfoView = struct {
    bitmaps: []const u8 = &.{},
    bitmap_count: usize = 0,
    signatures: []const u8 = &.{},
    signature_count: usize = 0,
    endian: cdr.Endian = .little,

    /// Look up the writer's result for `signature`. Returns null when the
    /// writer did not evaluate that filter.
    pub fn lookup(self: *const FilterInfoView, filter_signature: [16]u8) ?bool {
        var i: usize = 0;
        while (i < self.signature_count) : (i += 1) {
            const offset = i * 16;
            if (!std.mem.eql(u8, self.signatures[offset .. offset + 16], &filter_signature)) continue;
            const word_index = i / 32;
            if (word_index >= self.bitmap_count) return null;
            const word = std.mem.readInt(u32, self.bitmaps[word_index * 4 ..][0..4], self.endian);
            const bit: u5 = @intCast(31 - (i % 32));
            return (word & (@as(u32, 1) << bit)) != 0;
        }
        return null;
    }
};

/// Encode PID_CONTENT_FILTER_INFO for a set of filter signatures.
pub fn encodeFilterInfo(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    signatures: []const [16]u8,
    results: []const bool,
    endian: cdr.Endian,
) cdr.Error!void {
    if (signatures.len != results.len or signatures.len == 0) return error.Overflow;
    const words = (signatures.len + 31) / 32;
    var enc = cdr.Encoder.init(gpa, buf, endian);
    try enc.writeU32(@intCast(words));
    var word_index: usize = 0;
    while (word_index < words) : (word_index += 1) {
        var word: u32 = 0;
        var bit: usize = 0;
        while (bit < 32) : (bit += 1) {
            const index = word_index * 32 + bit;
            if (index >= signatures.len) break;
            if (results[index]) word |= @as(u32, 1) << @intCast(31 - bit);
        }
        try enc.writeU32(word);
    }
    try enc.writeU32(@intCast(signatures.len));
    for (signatures) |filter_signature| try enc.writeRaw(&filter_signature);
}

/// Decode a PID_CONTENT_FILTER_INFO value.
pub fn decodeFilterInfo(data: []const u8, endian: cdr.Endian) cdr.Error!FilterInfoView {
    var dec = cdr.Decoder.init(data, endian);
    const bitmap_count = try dec.readU32();
    if (bitmap_count == 0 or bitmap_count > 64) return error.Overflow;
    const bitmaps = try dec.readRaw(@as(usize, bitmap_count) * 4);
    const signature_count = try dec.readU32();
    if (signature_count == 0 or signature_count > 2048) return error.Overflow;
    if ((signature_count + 31) / 32 != bitmap_count) return error.Overflow;
    const signatures = try dec.readRaw(@as(usize, signature_count) * 16);
    return .{
        .bitmaps = bitmaps,
        .bitmap_count = bitmap_count,
        .signatures = signatures,
        .signature_count = signature_count,
        .endian = endian,
    };
}

test "content filter info round trip and lookup" {
    const sig_a = [_]u8{0x11} ** 16;
    const sig_b = [_]u8{0x22} ** 16;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try encodeFilterInfo(testing.allocator, &buf, &.{ sig_a, sig_b }, &.{ true, false }, .little);
    const info = try decodeFilterInfo(buf.items, .little);
    try testing.expectEqual(@as(?bool, true), info.lookup(sig_a));
    try testing.expectEqual(@as(?bool, false), info.lookup(sig_b));
    try testing.expectEqual(@as(?bool, null), info.lookup([_]u8{0x33} ** 16));
}

test "fuzz: random content filter payloads do not panic" {
    var prng = std.Random.DefaultPrng.init(0x6f726466);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    var iter: usize = 0;
    while (iter < 5000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        _ = decode(buf[0..len], .little) catch {};
        _ = decode(buf[0..len], .big) catch {};
        _ = decodeFilterInfo(buf[0..len], .little) catch {};
        _ = decodeFilterInfo(buf[0..len], .big) catch {};
    }
}
