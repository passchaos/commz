//! ParticipantMessageData (RTPS 2.5 section 9.3.1.5).
//!
//! Used by the built-in ParticipantMessage endpoints for liveliness. The
//! payload is a CDR struct:
//!   GuidPrefix_t participantGuidPrefix;
//!   unsigned long kind;
//!   sequence<octet> data;

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("../rtps/types.zig");

pub const Kind = enum(u32) {
    unknown = 0,
    automatic_liveliness = 1,
    manual_liveliness = 2,
};

pub const Message = struct {
    prefix: types.GuidPrefix,
    kind: Kind,
    data: []const u8,
};

pub fn write(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    prefix: types.GuidPrefix,
    kind: Kind,
    data: []const u8,
) cdr.Error!void {
    var enc = try cdr.beginEncapsulated(gpa, buf, .cdr_le);
    try enc.writeRaw(&prefix.bytes);
    try enc.writeU32(@intFromEnum(kind));
    try enc.write(@as([]const u8, data));
}

pub fn parse(payload: []const u8) cdr.Error!Message {
    const hdr = try cdr.parseEncapsulation(payload);
    if (payload.len < cdr.ENCAPSULATION_SIZE) return error.EndOfBuffer;
    var dec = cdr.Decoder.initWithVersion(
        payload[cdr.ENCAPSULATION_SIZE..],
        hdr.representation.endian(),
        hdr.representation.version(),
    );
    var prefix: types.GuidPrefix = undefined;
    @memcpy(&prefix.bytes, try dec.readRaw(12));
    const kind_value = try dec.readU32();
    const len = try dec.readU32();
    const data = try dec.readRaw(len);
    return .{
        .prefix = prefix,
        .kind = std.enums.fromInt(Kind, kind_value) orelse .unknown,
        .data = data,
    };
}

test "ParticipantMessageData round trip" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const prefix = types.GuidPrefix.random();
    try write(std.testing.allocator, &buf, prefix, .manual_liveliness, &.{ 0, 0 });
    const parsed = try parse(buf.items);
    try std.testing.expect(parsed.prefix.eql(prefix));
    try std.testing.expectEqual(Kind.manual_liveliness, parsed.kind);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, parsed.data);
}
