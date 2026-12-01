//! Reader-side ordered access (DDS 1.4 §2.2.3.6, PRESENTATION.ordered_access).
//!
//! A reader that requests ordered access presents samples from each writer in
//! the order the writer published them. Reliable readers hold out-of-order
//! samples until retransmission fills the gap; best-effort readers skip gaps
//! but still deliver the samples they did receive in sequence order.
//!
//! The hold is per reader and keeps at most one expected sequence number per
//! writer. Payloads are owned by the hold until released.

const std = @import("std");
const types = @import("../rtps/types.zig");

/// A sample captured while waiting for an earlier sequence number.
pub const Held = struct {
    payload: []u8,
    writer: types.Guid,
    sn: i64,
    status_info: u32,
    key_hash: ?[16]u8,
    has_key: bool,
    timestamp: types.Timestamp,
    related_identity: ?types.SampleIdentity = null,
    held_ns: i64,
};

/// Per-writer ordering state.
pub const WriterState = struct {
    writer: types.Guid,
    /// Next sequence number the reader may deliver.
    expected: i64,
    /// When a reliable gap first blocked delivery, zero when not blocked.
    waiting_since_ns: i64 = 0,
};

pub const Action = enum {
    /// The sample is next in order; deliver it immediately.
    deliver,
    /// The sample is ahead of a gap; hold it (reliable writers only).
    hold,
    /// The sample is behind the expected sequence number; drop it.
    stale,
    /// Best-effort gap: drain/skip up to this sample, then deliver it.
    deliver_after_gap,
};

pub const Observation = struct {
    action: Action,
    /// The expected sequence number before this observation.
    expected: i64,
};

/// A sample as handed to the hold by the participant.
pub const Member = struct {
    writer: types.Guid,
    sn: i64,
    payload: []const u8,
    status_info: u32 = 0,
    key_hash: ?[16]u8 = null,
    has_key: bool = false,
    timestamp: types.Timestamp = .{},
    related_identity: ?types.SampleIdentity = null,
};

/// Per-reader ordered-access hold. All methods are called with the
/// participant mutex held.
pub const Hold = struct {
    samples: std.ArrayListUnmanaged(Held) = .empty,
    states: std.ArrayListUnmanaged(WriterState) = .empty,

    pub fn deinit(self: *Hold, gpa: std.mem.Allocator) void {
        for (self.samples.items) |sample| gpa.free(sample.payload);
        self.samples.deinit(gpa);
        self.states.deinit(gpa);
    }

    fn findState(self: *Hold, writer: types.Guid) ?*WriterState {
        for (self.states.items) |*state| {
            if (state.writer.eql(writer)) return state;
        }
        return null;
    }

    fn findHeld(self: *Hold, writer: types.Guid, sn: i64) ?usize {
        for (self.samples.items, 0..) |sample, i| {
            if (sample.writer.eql(writer) and sample.sn == sn) return i;
        }
        return null;
    }

    /// Classify an incoming sample and update the expected sequence number.
    pub fn observe(
        self: *Hold,
        gpa: std.mem.Allocator,
        writer: types.Guid,
        sn: i64,
        reliable: bool,
        now: i64,
    ) Observation {
        if (self.findState(writer)) |state| {
            const expected = state.expected;
            if (sn < expected) return .{ .action = .stale, .expected = expected };
            if (sn == expected) {
                state.expected = sn + 1;
                state.waiting_since_ns = 0;
                return .{ .action = .deliver, .expected = expected };
            }
            if (reliable) {
                if (state.waiting_since_ns == 0) state.waiting_since_ns = now;
                return .{ .action = .hold, .expected = expected };
            }
            return .{ .action = .deliver_after_gap, .expected = expected };
        }
        self.states.append(gpa, .{ .writer = writer, .expected = sn + 1 }) catch {};
        return .{ .action = .deliver, .expected = sn };
    }

    /// Buffer an out-of-order sample.
    pub fn hold(self: *Hold, gpa: std.mem.Allocator, member: Member, now: i64) !void {
        const payload = try gpa.dupe(u8, member.payload);
        errdefer gpa.free(payload);
        try self.samples.append(gpa, .{
            .payload = payload,
            .writer = member.writer,
            .sn = member.sn,
            .status_info = member.status_info,
            .key_hash = member.key_hash,
            .has_key = member.has_key,
            .timestamp = member.timestamp,
            .related_identity = member.related_identity,
            .held_ns = now,
        });
    }

    /// Move every held sample that is now next-in-order into `out`, advancing
    /// the writer's expected sequence number. Payload ownership moves to the
    /// caller.
    pub fn drainContiguous(self: *Hold, gpa: std.mem.Allocator, writer: types.Guid, out: *std.ArrayListUnmanaged(Held)) void {
        const state = self.findState(writer) orelse return;
        while (self.findHeld(writer, state.expected)) |index| {
            const sample = self.samples.swapRemove(index);
            out.append(gpa, sample) catch {
                gpa.free(sample.payload);
                state.expected += 1;
                continue;
            };
            state.expected += 1;
            state.waiting_since_ns = 0;
        }
    }

    /// Best-effort gap handling: deliver held samples in order up to `target`,
    /// skipping missing sequence numbers, and advance the expected sequence
    /// number to `target`.
    pub fn drainAndSkip(self: *Hold, gpa: std.mem.Allocator, writer: types.Guid, target: i64, out: *std.ArrayListUnmanaged(Held)) void {
        const state = self.findState(writer) orelse return;
        while (state.expected < target) {
            if (self.findHeld(writer, state.expected)) |index| {
                const sample = self.samples.swapRemove(index);
                out.append(gpa, sample) catch {
                    gpa.free(sample.payload);
                    state.expected += 1;
                    continue;
                };
            }
            state.expected += 1;
        }
        state.waiting_since_ns = 0;
    }

    /// Force-release every held sample of `writer` in sequence order (writer
    /// removal or reliable-gap timeout). The expected sequence number moves
    /// past the highest released sample.
    pub fn forceRelease(self: *Hold, gpa: std.mem.Allocator, writer: types.Guid, out: *std.ArrayListUnmanaged(Held)) void {
        var i: usize = 0;
        var highest: i64 = 0;
        while (i < self.samples.items.len) {
            if (self.samples.items[i].writer.eql(writer)) {
                const sample = self.samples.swapRemove(i);
                if (sample.sn > highest) highest = sample.sn;
                out.append(gpa, sample) catch gpa.free(sample.payload);
            } else {
                i += 1;
            }
        }
        if (out.items.len > 1) sortBySn(out.items);
        if (self.findState(writer)) |state| {
            if (highest >= state.expected) state.expected = highest + 1;
            state.waiting_since_ns = 0;
        }
    }

    /// Whether a reliable writer has been blocked on a gap for `timeout_ns`.
    pub fn blockedFor(self: *const Hold, writer: types.Guid, now: i64, timeout_ns: i64) bool {
        for (self.states.items) |state| {
            if (!state.writer.eql(writer)) continue;
            if (state.waiting_since_ns == 0) return false;
            return now - state.waiting_since_ns >= timeout_ns;
        }
        return false;
    }

    /// Writers with a blocked reliable gap that expired.
    pub fn expiredWriters(self: *const Hold, gpa: std.mem.Allocator, now: i64, timeout_ns: i64, out: *std.ArrayListUnmanaged(types.Guid)) void {
        for (self.states.items) |state| {
            if (state.waiting_since_ns == 0) continue;
            if (now - state.waiting_since_ns < timeout_ns) continue;
            out.append(gpa, state.writer) catch {};
        }
    }

    /// Forget one writer's ordering state and buffered samples.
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
        while (j < self.states.items.len) {
            if (self.states.items[j].writer.eql(writer)) {
                _ = self.states.swapRemove(j);
            } else {
                j += 1;
            }
        }
    }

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
};

const testing = std.testing;

fn testGuid(prefix_byte: u8) types.Guid {
    return .{
        .prefix = .{ .bytes = [_]u8{prefix_byte} ** 12 },
        .entity = .{ .key = .{ 1, 2, 3 }, .kind = 0x02 },
    };
}

test "ordered hold delivers contiguous samples in sequence order" {
    const gpa = testing.allocator;
    var hold: Hold = .{};
    defer hold.deinit(gpa);
    const writer = testGuid(1);

    try testing.expectEqual(Action.deliver, hold.observe(gpa, writer, 1, true, 0).action);
    try testing.expectEqual(Action.hold, hold.observe(gpa, writer, 3, true, 10).action);
    try hold.hold(gpa, .{ .writer = writer, .sn = 3, .payload = "c" }, 10);
    try testing.expectEqual(Action.hold, hold.observe(gpa, writer, 4, true, 10).action);
    try hold.hold(gpa, .{ .writer = writer, .sn = 4, .payload = "d" }, 10);

    // Sample 2 fills the gap; 3 and 4 become ready in order.
    try testing.expectEqual(Action.deliver, hold.observe(gpa, writer, 2, true, 20).action);
    var ready: std.ArrayListUnmanaged(Held) = .empty;
    defer ready.deinit(gpa);
    hold.drainContiguous(gpa, writer, &ready);
    defer for (ready.items) |sample| gpa.free(sample.payload);
    try testing.expectEqual(@as(usize, 2), ready.items.len);
    try testing.expectEqual(@as(i64, 3), ready.items[0].sn);
    try testing.expectEqual(@as(i64, 4), ready.items[1].sn);

    // Everything below the expected number is stale.
    try testing.expectEqual(Action.stale, hold.observe(gpa, writer, 3, true, 30).action);
}

test "best-effort ordered hold skips gaps and keeps received order" {
    const gpa = testing.allocator;
    var hold: Hold = .{};
    defer hold.deinit(gpa);
    const writer = testGuid(2);

    try testing.expectEqual(Action.deliver, hold.observe(gpa, writer, 1, false, 0).action);
    try testing.expectEqual(Action.deliver_after_gap, hold.observe(gpa, writer, 4, false, 0).action);
    try hold.hold(gpa, .{ .writer = writer, .sn = 2, .payload = "b" }, 0);
    try hold.hold(gpa, .{ .writer = writer, .sn = 5, .payload = "e" }, 0);

    var ready: std.ArrayListUnmanaged(Held) = .empty;
    defer ready.deinit(gpa);
    hold.drainAndSkip(gpa, writer, 4, &ready);
    defer for (ready.items) |sample| gpa.free(sample.payload);
    try testing.expectEqual(@as(usize, 1), ready.items.len);
    try testing.expectEqual(@as(i64, 2), ready.items[0].sn);

    // The expected number is now 4; 5 is held and not yet contiguous.
    try testing.expectEqual(Action.deliver_after_gap, hold.observe(gpa, writer, 6, false, 0).action);
    var ready2: std.ArrayListUnmanaged(Held) = .empty;
    defer ready2.deinit(gpa);
    hold.drainAndSkip(gpa, writer, 6, &ready2);
    defer for (ready2.items) |sample| gpa.free(sample.payload);
    try testing.expectEqual(@as(usize, 1), ready2.items.len);
    try testing.expectEqual(@as(i64, 5), ready2.items[0].sn);
}

test "ordered hold force-releases sorted samples and tracks timeouts" {
    const gpa = testing.allocator;
    var hold: Hold = .{};
    defer hold.deinit(gpa);
    const writer = testGuid(3);

    _ = hold.observe(gpa, writer, 1, true, 0);
    _ = hold.observe(gpa, writer, 3, true, 100);
    try hold.hold(gpa, .{ .writer = writer, .sn = 3, .payload = "c" }, 100);
    try hold.hold(gpa, .{ .writer = writer, .sn = 5, .payload = "e" }, 100);
    try testing.expect(!hold.blockedFor(writer, 150, 100));
    try testing.expect(hold.blockedFor(writer, 250, 100));
    try testing.expect(!hold.blockedFor(writer, 130, 40));

    var ready: std.ArrayListUnmanaged(Held) = .empty;
    defer ready.deinit(gpa);
    hold.forceRelease(gpa, writer, &ready);
    defer for (ready.items) |sample| gpa.free(sample.payload);
    try testing.expectEqual(@as(usize, 2), ready.items.len);
    try testing.expectEqual(@as(i64, 3), ready.items[0].sn);
    try testing.expectEqual(@as(i64, 5), ready.items[1].sn);
    try testing.expect(!hold.blockedFor(writer, 200, 100));
}
