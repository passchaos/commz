//! DDS PropertyQosPolicy (DDS 1.4 / DDS-Security 1.1 §7.2.5).
//!
//! The policy is a sequence of named string properties plus a sequence of
//! named binary properties. Only entries with `propagate = true` are written;
//! received entries are always marked propagated. The wire value is a CDR
//! blob carried in `PID_PROPERTY_LIST` on SPDP/SEDP parameter lists.

const std = @import("std");
const cdr = @import("../cdr.zig");

pub const Property = struct {
    name: []const u8,
    value: []const u8,
    propagate: bool = true,
};

pub const BinaryProperty = struct {
    name: []const u8,
    value: []const u8,
    propagate: bool = true,
};

pub const Set = struct {
    properties: []const Property = &.{},
    binary_properties: []const BinaryProperty = &.{},

    pub fn isEmpty(self: Set) bool {
        return self.properties.len == 0 and self.binary_properties.len == 0;
    }
};

pub const Error = cdr.Error || error{TooManyProperties};

/// Maximum entries accepted from the wire. Real policies carry a handful of
/// security or application properties; the cap bounds allocation on malformed
/// input.
pub const MAX_ENTRIES: u32 = 256;

/// Serialize the policy value for `PID_PROPERTY_LIST`. Only propagated entries
/// are written, matching FastDDS/RTI.
pub fn encode(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), set: Set, endian: cdr.Endian) cdr.Error!void {
    var enc = cdr.Encoder.init(gpa, buf, endian);
    var count: u32 = 0;
    for (set.properties) |entry| {
        if (entry.propagate) count += 1;
    }
    try enc.writeU32(count);
    for (set.properties) |entry| {
        if (!entry.propagate) continue;
        try enc.writeString(entry.name);
        try enc.writeString(entry.value);
    }
    var binary_count: u32 = 0;
    for (set.binary_properties) |entry| {
        if (entry.propagate) binary_count += 1;
    }
    try enc.writeU32(binary_count);
    for (set.binary_properties) |entry| {
        if (!entry.propagate) continue;
        try enc.writeString(entry.name);
        try enc.writeU32(@intCast(entry.value.len));
        try enc.writeRaw(entry.value);
    }
}

/// Decode a `PID_PROPERTY_LIST` value into owned strings and arrays.
pub fn decode(gpa: std.mem.Allocator, data: []const u8, endian: cdr.Endian) Error!Owned {
    var dec = cdr.Decoder.init(data, endian);
    const count = try dec.readU32();
    if (count > MAX_ENTRIES) return error.TooManyProperties;
    var owned = Owned{};
    errdefer owned.deinit(gpa);
    if (count != 0) {
        owned.properties = try gpa.alloc(Property, count);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const name_slice = try dec.readString();
            const name = try gpa.dupe(u8, name_slice);
            errdefer gpa.free(name);
            const value_slice = try dec.readString();
            const value = try gpa.dupe(u8, value_slice);
            owned.properties[i] = .{ .name = name, .value = value };
            owned.property_count = i + 1;
        }
    }
    // Older RTPS versions omit the binary sequence when it is empty.
    if (dec.remaining() == 0) return owned;
    const binary_count = dec.readU32() catch |err| switch (err) {
        error.EndOfBuffer => return owned,
        else => return err,
    };
    if (binary_count > MAX_ENTRIES) return error.TooManyProperties;
    if (binary_count != 0) {
        owned.binary_properties = try gpa.alloc(BinaryProperty, binary_count);
        owned.binary_count = binary_count;
        var i: usize = 0;
        while (i < binary_count) : (i += 1) {
            const name_slice = try dec.readString();
            const name = try gpa.dupe(u8, name_slice);
            errdefer gpa.free(name);
            const len = try dec.readU32();
            if (len > dec.remaining()) return error.EndOfBuffer;
            const value = try gpa.dupe(u8, try dec.readRaw(len));
            owned.binary_properties[i] = .{ .name = name, .value = value };
            owned.binary_count = i + 1;
        }
    }
    return owned;
}

/// Deep copy of a property policy. Used when discovery payloads are freed but
/// the properties must outlive them.
pub const Owned = struct {
    properties: []Property = &.{},
    property_count: usize = 0,
    binary_properties: []BinaryProperty = &.{},
    binary_count: usize = 0,

    pub fn init(gpa: std.mem.Allocator, set: Set) cdr.Error!Owned {
        var owned = Owned{};
        errdefer owned.deinit(gpa);
        if (set.properties.len != 0) {
            owned.properties = try gpa.alloc(Property, set.properties.len);
            for (set.properties, 0..) |entry, i| {
                const name = try gpa.dupe(u8, entry.name);
                errdefer gpa.free(name);
                const value = try gpa.dupe(u8, entry.value);
                owned.properties[i] = .{ .name = name, .value = value, .propagate = entry.propagate };
                owned.property_count = i + 1;
            }
        }
        if (set.binary_properties.len != 0) {
            owned.binary_properties = try gpa.alloc(BinaryProperty, set.binary_properties.len);
            for (set.binary_properties, 0..) |entry, i| {
                const name = try gpa.dupe(u8, entry.name);
                errdefer gpa.free(name);
                const value = try gpa.dupe(u8, entry.value);
                owned.binary_properties[i] = .{ .name = name, .value = value, .propagate = entry.propagate };
                owned.binary_count = i + 1;
            }
        }
        return owned;
    }

    pub fn view(self: *const Owned) Set {
        return .{
            .properties = self.properties[0..self.property_count],
            .binary_properties = self.binary_properties[0..self.binary_count],
        };
    }

    pub fn deinit(self: *Owned, gpa: std.mem.Allocator) void {
        for (self.properties[0..self.property_count]) |entry| {
            gpa.free(entry.name);
            gpa.free(entry.value);
        }
        for (self.binary_properties[0..self.binary_count]) |entry| {
            gpa.free(entry.name);
            gpa.free(entry.value);
        }
        if (self.properties.len != 0) gpa.free(self.properties);
        if (self.binary_properties.len != 0) gpa.free(self.binary_properties);
        self.* = .{};
    }

    pub fn find(self: *const Owned, name: []const u8) ?[]const u8 {
        for (self.properties[0..self.property_count]) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }
};

test "PropertyQosPolicy wire round trip" {
    const gpa = std.testing.allocator;
    const set = Set{
        .properties = &.{
            .{ .name = "ddsz.test", .value = "alpha" },
            .{ .name = "hidden", .value = "secret", .propagate = false },
        },
        .binary_properties = &.{
            .{ .name = "blob", .value = &.{ 1, 2, 3, 4 } },
        },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, set, .little);

    var decoded = try decode(gpa, buf.items, .little);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), decoded.property_count);
    try std.testing.expectEqualStrings("ddsz.test", decoded.properties[0].name);
    try std.testing.expectEqualStrings("alpha", decoded.properties[0].value);
    try std.testing.expect(decoded.properties[0].propagate);
    try std.testing.expectEqual(@as(usize, 1), decoded.binary_count);
    try std.testing.expectEqualStrings("blob", decoded.binary_properties[0].name);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, decoded.binary_properties[0].value);

    var copy = try Owned.init(gpa, set);
    defer copy.deinit(gpa);
    try std.testing.expectEqualStrings("alpha", copy.find("ddsz.test").?);
    try std.testing.expect(copy.find("hidden") != null);
}
