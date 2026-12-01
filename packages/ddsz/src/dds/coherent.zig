//! Coherent sets (DDS 1.4 §2.2.3.6, DDSI-RTPS 2.5 §8.7.6).
//!
//! A writer opens a coherent set with `beginCoherentSet`, writes samples, and
//! closes it with `endCoherentSet`. Every DATA submessage of a member carries
//! `PID_COHERENT_SET` with the sequence number of the set's first sample. The
//! writer closes the set with an end-of-coherent-set (ECS) marker: a DATA
//! submessage that carries no serialized payload and tags itself with
//! `SEQUENCENUMBER_UNKNOWN`. Its own sequence number is one past the set's
//! last member, so a reader can tell whether it received the whole set.
//!
//! Readers whose PRESENTATION QoS requests `coherent_access` hold the members
//! back and only make them available together, once the set is known to be
//! complete. This module owns the wire encoding and the hold; the participant
//! drives the state machine because it owns the sequence-number bookkeeping.

const std = @import("std");
const types = @import("../rtps/types.zig");
const parameter = @import("../rtps/parameter.zig");
const wire = @import("../rtps/wire.zig");

/// RTPS 2.5 Table 9.20: inline QoS parameters carried by DATA and DATA_FRAG.
pub const PID_COHERENT_SET: u16 = 0x0056;
/// Group sequence number of the first sample update of the coherent set
/// across every DataWriter of one Publisher.
pub const PID_GROUP_COHERENT_SET: u16 = 0x0063;
/// Group sequence number of this sample update within its Publisher.
pub const PID_GROUP_SEQ_NUM: u16 = 0x0064;

/// `SEQUENCENUMBER_UNKNOWN` (RTPS 2.5 §9.4.2.5) as an i64. Also the value the
/// writer puts in the ECS marker's `PID_COHERENT_SET`.
pub const SEQUENCENUMBER_UNKNOWN: i64 = -1;

/// Encoded size of `PID_COHERENT_SET` plus the parameter-list sentinel:
/// 4-byte header + 8-byte SequenceNumber + 4-byte sentinel.
pub const INLINE_QOS_LEN: usize = 16;

/// Largest inline QoS emitted for a coherent set: `PID_COHERENT_SET`,
/// `PID_GROUP_COHERENT_SET`, `PID_GROUP_SEQ_NUM` and the sentinel.
pub const TAGS_LEN: usize = 3 * 12 + 4;

/// Coherent-set identifiers attached to one sample.
pub const SetTags = struct {
    /// PID_COHERENT_SET: first writer sequence number of the set, or
    /// `SEQUENCENUMBER_UNKNOWN` for an end-of-coherent-set marker.
    set_first: i64,
    /// PID_GROUP_COHERENT_SET: publisher-wide first group sequence number.
    group_set: ?i64 = null,
    /// PID_GROUP_SEQ_NUM: publisher-wide sequence number of this sample.
    group_sn: ?i64 = null,
};

fn writeSnParam(buf: *[TAGS_LEN]u8, pos: usize, id: u16, value: i64) usize {
    std.mem.writeInt(u16, buf[pos..][0..2], id, .little);
    std.mem.writeInt(u16, buf[pos + 2 ..][0..2], 8, .little);
    const sn = types.SequenceNumber.fromI64(value);
    std.mem.writeInt(i32, buf[pos + 4 ..][0..4], sn.high, .little);
    std.mem.writeInt(u32, buf[pos + 8 ..][0..4], sn.low, .little);
    return pos + 12;
}

/// Encode the inline QoS of a coherent-set member or end marker.
pub fn encodeTags(buf: *[TAGS_LEN]u8, tags: SetTags) []const u8 {
    var pos: usize = 0;
    pos = writeSnParam(buf, pos, PID_COHERENT_SET, tags.set_first);
    if (tags.group_set) |value| pos = writeSnParam(buf, pos, PID_GROUP_COHERENT_SET, value);
    if (tags.group_sn) |value| pos = writeSnParam(buf, pos, PID_GROUP_SEQ_NUM, value);
    std.mem.writeInt(u16, buf[pos..][0..2], parameter.PID_SENTINEL, .little);
    std.mem.writeInt(u16, buf[pos + 2 ..][0..2], 0, .little);
    pos += 4;
    return buf[0..pos];
}

/// Encode the inline QoS of a coherent-set member: `PID_COHERENT_SET` with
/// the sequence number of the set's first sample, followed by the sentinel.
pub fn encodeInlineQos(buf: *[INLINE_QOS_LEN]u8, set_first: i64) []const u8 {
    var tags_buf: [TAGS_LEN]u8 = undefined;
    const bytes = encodeTags(&tags_buf, .{ .set_first = set_first });
    @memcpy(buf, bytes);
    return buf[0..bytes.len];
}

/// Coherent-set parameters found in an inline QoS list.
pub const InlineTags = struct {
    set_first: ?i64 = null,
    group_set: ?i64 = null,
    group_sn: ?i64 = null,
};

fn readSn(value: []const u8, endian: types.Endian) ?i64 {
    if (value.len < 8) return null;
    const high = std.mem.readInt(i32, value[0..4], endian);
    const low = std.mem.readInt(u32, value[4..8], endian);
    return (@as(i64, high) << 32) + @as(i64, low);
}

/// Scan an inline QoS parameter list for every coherent-set parameter.
pub fn findTags(inline_qos: []const u8, endian: types.Endian) InlineTags {
    var out: InlineTags = .{};
    var it = parameter.Iterator{ .data = inline_qos, .endian = endian };
    while (it.next() catch null) |param| {
        switch (param.id) {
            PID_COHERENT_SET => out.set_first = readSn(param.value, endian),
            PID_GROUP_COHERENT_SET => out.group_set = readSn(param.value, endian),
            PID_GROUP_SEQ_NUM => out.group_sn = readSn(param.value, endian),
            else => {},
        }
    }
    return out;
}

/// Decode `PID_COHERENT_SET` from an inline QoS parameter list. Returns the
/// sequence number of the set's first sample, or null when the parameter is
/// absent or malformed.
pub fn findSetFirst(inline_qos: []const u8, endian: types.Endian) ?i64 {
    return findTags(inline_qos, endian).set_first;
}

/// A sample captured while its coherent set is still open. The payload is
/// owned by the hold.
pub const Held = struct {
    payload: []u8,
    writer: types.Guid,
    set_first: i64,
    sn: i64,
    /// Publisher-wide coherent-set id and sample order, when present.
    group_set: ?i64 = null,
    group_sn: ?i64 = null,
    status_info: u32,
    key_hash: ?[16]u8,
    has_key: bool,
    timestamp: types.Timestamp,
    related_identity: ?types.SampleIdentity = null,
    held_ns: i64,
};

/// One coherent set that a reader is buffering. `end_sn` is zero while the
/// set is still open; once the writer moves past it (a new set, a plain
/// sample, or the ECS marker at sequence number `end_sn`) the reader waits
/// until every member below `end_sn` has arrived before releasing it.
pub const OpenSet = struct {
    writer: types.Guid,
    set_first: i64,
    /// PID_GROUP_COHERENT_SET when the publisher produced a group set.
    group_set: ?i64 = null,
    end_sn: i64 = 0,
    first_held_ns: i64,
    members: u32 = 0,
};

/// Highest set-first sequence number already released per writer. Members
/// that show up after their set was released are delivered directly instead
/// of opening a new set that would never be closed.
pub const ReleasedSet = struct {
    writer: types.Guid,
    set_first: i64,
};

/// A coherent-set member as handed to the hold by the participant.
pub const Member = struct {
    writer: types.Guid,
    set_first: i64,
    sn: i64,
    payload: []const u8,
    group_set: ?i64 = null,
    group_sn: ?i64 = null,
    status_info: u32 = 0,
    key_hash: ?[16]u8 = null,
    has_key: bool = false,
    timestamp: types.Timestamp = .{},
    related_identity: ?types.SampleIdentity = null,
};

/// Per-reader coherent-set hold. All methods are called with the participant
/// mutex held; allocation failures drop the sample rather than the set so a
/// transient OOM cannot corrupt the sequence bookkeeping.
pub const Hold = struct {
    samples: std.ArrayListUnmanaged(Held) = .empty,
    open: std.ArrayListUnmanaged(OpenSet) = .empty,
    released: std.ArrayListUnmanaged(ReleasedSet) = .empty,

    pub fn deinit(self: *Hold, gpa: std.mem.Allocator) void {
        for (self.samples.items) |sample| gpa.free(sample.payload);
        self.samples.deinit(gpa);
        self.open.deinit(gpa);
        self.released.deinit(gpa);
    }

    pub fn isEmpty(self: *const Hold) bool {
        return self.open.items.len == 0 and self.samples.items.len == 0;
    }

    /// Remember that `set_first` has been released for `writer`.
    pub fn noteReleased(self: *Hold, gpa: std.mem.Allocator, writer: types.Guid, set_first: i64) void {
        for (self.released.items) |*entry| {
            if (!entry.writer.eql(writer)) continue;
            if (set_first > entry.set_first) entry.set_first = set_first;
            return;
        }
        self.released.append(gpa, .{ .writer = writer, .set_first = set_first }) catch {};
    }

    /// Whether a set with this id was already released.
    pub fn wasReleased(self: *const Hold, writer: types.Guid, set_first: i64) bool {
        for (self.released.items) |entry| {
            if (entry.writer.eql(writer) and set_first <= entry.set_first) return true;
        }
        return false;
    }

    /// Forget every set and buffered member of one writer, e.g. when its
    /// endpoint disappears.
    pub fn dropWriter(self: *Hold, gpa: std.mem.Allocator, writer: types.Guid) void {
        var i: usize = 0;
        while (i < self.samples.items.len) {
            if (self.samples.items[i].writer.eql(writer)) {
                const sample = self.samples.swapRemove(i);
                gpa.free(sample.payload);
            } else {
                i += 1;
            }
        }
        var j: usize = 0;
        while (j < self.open.items.len) {
            if (self.open.items[j].writer.eql(writer)) {
                _ = self.open.swapRemove(j);
            } else {
                j += 1;
            }
        }
        var k: usize = 0;
        while (k < self.released.items.len) {
            if (self.released.items[k].writer.eql(writer)) {
                _ = self.released.swapRemove(k);
            } else {
                k += 1;
            }
        }
    }

    /// The set a new member with `set_first` belongs to, if it is buffered.
    pub fn findSet(self: *Hold, writer: types.Guid, set_first: i64) ?*OpenSet {
        for (self.open.items) |*set| {
            if (set.writer.eql(writer) and set.set_first == set_first) return set;
        }
        return null;
    }

    /// The set that is still accepting new members, if any.
    pub fn openSet(self: *Hold, writer: types.Guid) ?*OpenSet {
        for (self.open.items) |*set| {
            if (set.writer.eql(writer) and set.end_sn == 0) return set;
        }
        return null;
    }

    /// Highest set-first sequence number buffered for a writer, used to tell
    /// a late repair of an already-released set from a genuinely new one.
    pub fn newestSetFirst(self: *const Hold, writer: types.Guid) ?i64 {
        var newest: ?i64 = null;
        for (self.open.items) |set| {
            if (!set.writer.eql(writer)) continue;
            if (newest == null or set.set_first > newest.?) newest = set.set_first;
        }
        return newest;
    }

    pub fn startSet(self: *Hold, gpa: std.mem.Allocator, writer: types.Guid, set_first: i64, group_set: ?i64, now: i64) !void {
        try self.open.append(gpa, .{
            .writer = writer,
            .set_first = set_first,
            .group_set = group_set,
            .first_held_ns = now,
        });
    }

    /// Mark the open set of `writer` as ending at `end_sn` (the sequence
    /// number of the sample or ECS marker that follows its last member).
    pub fn endSet(self: *Hold, writer: types.Guid, end_sn: i64, group_set: ?i64) void {
        if (self.openSet(writer)) |set| {
            set.end_sn = end_sn;
            if (set.group_set == null) set.group_set = group_set;
        }
    }

    pub fn appendHeld(self: *Hold, gpa: std.mem.Allocator, member: Member, now: i64) !void {
        const payload = try gpa.dupe(u8, member.payload);
        errdefer gpa.free(payload);
        try self.samples.append(gpa, .{
            .payload = payload,
            .writer = member.writer,
            .set_first = member.set_first,
            .sn = member.sn,
            .group_set = member.group_set,
            .group_sn = member.group_sn,
            .status_info = member.status_info,
            .key_hash = member.key_hash,
            .has_key = member.has_key,
            .timestamp = member.timestamp,
            .related_identity = member.related_identity,
            .held_ns = now,
        });
        if (self.findSet(member.writer, member.set_first)) |set| {
            set.members += 1;
            if (set.group_set == null) set.group_set = member.group_set;
        }
    }

    /// Move every buffered member of one set into `out` and forget the set.
    /// Payload ownership passes to the caller. Allocation failures in `out`
    /// free that member's payload.
    pub fn takeSet(
        self: *Hold,
        gpa: std.mem.Allocator,
        writer: types.Guid,
        set_first: i64,
        out: *std.ArrayListUnmanaged(Held),
    ) void {
        var i: usize = 0;
        while (i < self.samples.items.len) {
            const sample = self.samples.items[i];
            if (sample.writer.eql(writer) and sample.set_first == set_first) {
                out.append(gpa, sample) catch gpa.free(sample.payload);
                _ = self.samples.swapRemove(i);
            } else {
                i += 1;
            }
        }
        var j: usize = 0;
        while (j < self.open.items.len) {
            const set = self.open.items[j];
            if (set.writer.eql(writer) and set.set_first == set_first) {
                _ = self.open.swapRemove(j);
            } else {
                j += 1;
            }
        }
        self.noteReleased(gpa, writer, set_first);
    }

    /// Move every buffered member of one publisher group set into `out` and
    /// forget its open sets. Payload ownership passes to the caller.
    pub fn takeGroup(
        self: *Hold,
        gpa: std.mem.Allocator,
        prefix: types.GuidPrefix,
        group_set: i64,
        out: *std.ArrayListUnmanaged(Held),
    ) void {
        var i: usize = 0;
        while (i < self.samples.items.len) {
            const sample = self.samples.items[i];
            if (sample.group_set != null and sample.group_set.? == group_set and
                sample.writer.prefix.eql(prefix))
            {
                out.append(gpa, sample) catch gpa.free(sample.payload);
                _ = self.samples.swapRemove(i);
            } else {
                i += 1;
            }
        }
        var j: usize = 0;
        while (j < self.open.items.len) {
            const set = self.open.items[j];
            if (set.group_set != null and set.group_set.? == group_set and
                set.writer.prefix.eql(prefix))
            {
                self.noteReleased(gpa, set.writer, set.set_first);
                _ = self.open.swapRemove(j);
            } else {
                j += 1;
            }
        }
    }

    /// Whether any buffered set for `writer` has exceeded `timeout_ns`.
    pub fn expired(self: *const Hold, writer: types.Guid, now: i64, timeout_ns: i64) bool {
        for (self.open.items) |set| {
            if (!set.writer.eql(writer)) continue;
            if (now - set.first_held_ns >= timeout_ns) return true;
        }
        return false;
    }

    /// Release buffered members in writer order.
    pub fn sortBySn(entries: []Held) void {
        var i: usize = 1;
        while (i < entries.len) : (i += 1) {
            const item = entries[i];
            var j = i;
            while (j > 0 and entries[j - 1].sn > item.sn) : (j -= 1) {
                entries[j] = entries[j - 1];
            }
            entries[j] = item;
        }
    }

    /// Release buffered members in publisher write order. Members without a
    /// group sequence number fall back to their writer sequence number.
    pub fn sortByGroupSn(entries: []Held) void {
        var i: usize = 1;
        while (i < entries.len) : (i += 1) {
            const item = entries[i];
            var j = i;
            while (j > 0 and heldBefore(item, entries[j - 1])) : (j -= 1) {
                entries[j] = entries[j - 1];
            }
            entries[j] = item;
        }
    }

    fn heldBefore(a: Held, b: Held) bool {
        if (a.group_sn) |a_sn| {
            if (b.group_sn) |b_sn| return a_sn < b_sn;
            return true;
        }
        if (b.group_sn != null) return false;
        if (!a.writer.eql(b.writer)) return false;
        return a.sn < b.sn;
    }
};

const testing = std.testing;

fn testGuid(prefix_byte: u8, kind: u8) types.Guid {
    return .{
        .prefix = .{ .bytes = [_]u8{prefix_byte} ** 12 },
        .entity = .{ .key = .{ 1, 2, 3 }, .kind = kind },
    };
}

test "coherent set inline qos encodes PID_COHERENT_SET little endian" {
    var buf: [INLINE_QOS_LEN]u8 = undefined;
    const bytes = encodeInlineQos(&buf, 0x1_0000_0002);
    try testing.expectEqualSlices(u8, &.{
        0x56, 0x00, // PID_COHERENT_SET
        0x08, 0x00, // length
        0x01, 0x00, 0x00, 0x00, // high = 1
        0x02, 0x00, 0x00, 0x00, // low = 2
        0x01, 0x00, 0x00, 0x00, // sentinel
    }, bytes);
    try testing.expectEqual(@as(?i64, 0x1_0000_0002), findSetFirst(bytes, .little));
}

test "coherent set inline qos decodes big endian peers" {
    var buf: [INLINE_QOS_LEN]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], PID_COHERENT_SET, .big);
    std.mem.writeInt(u16, buf[2..4], 8, .big);
    std.mem.writeInt(i32, buf[4..8], 0, .big);
    std.mem.writeInt(u32, buf[8..12], 7, .big);
    std.mem.writeInt(u16, buf[12..14], parameter.PID_SENTINEL, .big);
    std.mem.writeInt(u16, buf[14..16], 0, .big);
    try testing.expectEqual(@as(?i64, 7), findSetFirst(buf[0..], .big));
    try testing.expect(findSetFirst(buf[0..], .little) == null or findSetFirst(buf[0..], .little).? != 7);
}

test "coherent set unknown marker round trips" {
    var buf: [INLINE_QOS_LEN]u8 = undefined;
    const bytes = encodeInlineQos(&buf, SEQUENCENUMBER_UNKNOWN);
    try testing.expectEqual(@as(?i64, SEQUENCENUMBER_UNKNOWN), findSetFirst(bytes, .little));
}

test "coherent set group tags round trip" {
    var buf: [TAGS_LEN]u8 = undefined;
    const bytes = encodeTags(&buf, .{
        .set_first = 5,
        .group_set = 0x1_0000_0002,
        .group_sn = 7,
    });
    try testing.expectEqual(TAGS_LEN, bytes.len);
    const tags = findTags(bytes, .little);
    try testing.expectEqual(@as(?i64, 5), tags.set_first);
    try testing.expectEqual(@as(?i64, 0x1_0000_0002), tags.group_set);
    try testing.expectEqual(@as(?i64, 7), tags.group_sn);

    var small: [INLINE_QOS_LEN]u8 = undefined;
    const plain = encodeInlineQos(&small, 9);
    try testing.expectEqual(INLINE_QOS_LEN, plain.len);
    const plain_tags = findTags(plain, .little);
    try testing.expectEqual(@as(?i64, 9), plain_tags.set_first);
    try testing.expect(plain_tags.group_set == null);
    try testing.expect(plain_tags.group_sn == null);
}

test "hold keeps sets separate and releases in writer order" {
    const gpa = testing.allocator;
    var hold: Hold = .{};
    defer hold.deinit(gpa);

    const writer = testGuid(1, 0x02);
    try hold.startSet(gpa, writer, 10, null, 1);
    try hold.appendHeld(gpa, .{ .writer = writer, .set_first = 10, .sn = 12, .payload = "c" }, 1);
    try hold.appendHeld(gpa, .{ .writer = writer, .set_first = 10, .sn = 10, .payload = "a" }, 1);
    try hold.appendHeld(gpa, .{ .writer = writer, .set_first = 10, .sn = 11, .payload = "b" }, 1);
    hold.endSet(writer, 13, null);
    try testing.expect(hold.openSet(writer) == null);

    // A new set may open while the first waits for repair.
    try hold.startSet(gpa, writer, 14, null, 2);
    try hold.appendHeld(gpa, .{ .writer = writer, .set_first = 14, .sn = 14, .payload = "d" }, 2);

    var released: std.ArrayListUnmanaged(Held) = .empty;
    defer released.deinit(gpa);
    hold.takeSet(gpa, writer, 10, &released);
    defer for (released.items) |sample| gpa.free(sample.payload);
    try testing.expectEqual(@as(usize, 3), released.items.len);
    Hold.sortBySn(released.items);
    try testing.expectEqualStrings("a", released.items[0].payload);
    try testing.expectEqualStrings("b", released.items[1].payload);
    try testing.expectEqualStrings("c", released.items[2].payload);

    // The second set is untouched.
    try testing.expect(hold.findSet(writer, 14) != null);
    try testing.expectEqual(@as(usize, 1), hold.samples.items.len);
}

test "hold reports expired sets" {
    const gpa = testing.allocator;
    var hold: Hold = .{};
    defer hold.deinit(gpa);
    const writer = testGuid(3, 0x02);
    try hold.startSet(gpa, writer, 1, null, 100);
    try testing.expect(!hold.expired(writer, 150, 100));
    try testing.expect(hold.expired(writer, 200, 100));
}

test "coherent set inline qos round trips through a DATA submessage" {
    const gpa = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var builder = try wire.Builder.init(gpa, &buf, .{ .bytes = [_]u8{7} ** 12 }, .little);
    var qos_buf: [INLINE_QOS_LEN]u8 = undefined;
    const qos_bytes = encodeInlineQos(&qos_buf, 42);
    try builder.addData(
        types.EntityId.unknown,
        types.EntityId.fromU32(0x000002c2),
        types.SequenceNumber.fromI64(42),
        qos_bytes,
        "body",
        false,
    );

    var message = try wire.Message.parse(buf.items);
    var saw_data = false;
    while (try message.next()) |sub| {
        if (sub.kind != .data) continue;
        const view = try wire.DataView.parse(sub);
        try testing.expectEqual(@as(?i64, 42), findSetFirst(view.inline_qos.?, view.endian));
        try testing.expectEqualStrings("body", view.payload[0..4]);
        saw_data = true;
    }
    try testing.expect(saw_data);
}

test "released sets reject late members and drop with the writer" {
    const gpa = testing.allocator;
    var hold: Hold = .{};
    defer hold.deinit(gpa);
    const writer = testGuid(5, 0x02);
    try hold.startSet(gpa, writer, 4, null, 1);
    try hold.appendHeld(gpa, .{ .writer = writer, .set_first = 4, .sn = 4, .payload = "a" }, 1);
    var released: std.ArrayListUnmanaged(Held) = .empty;
    defer released.deinit(gpa);
    hold.takeSet(gpa, writer, 4, &released);
    for (released.items) |sample| gpa.free(sample.payload);
    try testing.expect(hold.wasReleased(writer, 4));
    try testing.expect(hold.wasReleased(writer, 1));
    try testing.expect(!hold.wasReleased(writer, 5));

    try hold.startSet(gpa, writer, 9, null, 2);
    try hold.appendHeld(gpa, .{ .writer = writer, .set_first = 9, .sn = 9, .payload = "b" }, 2);
    hold.dropWriter(gpa, writer);
    try testing.expect(hold.isEmpty());
    try testing.expectEqual(@as(usize, 0), hold.released.items.len);
}
