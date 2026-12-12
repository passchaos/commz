//! RTPS reliable receive window: gap tracking and ACKNACK bitmap construction.

const std = @import("std");
const types = @import("../rtps/types.zig");

/// Receive window depth. It must cover the writer's history depth: the reader
/// keeps consuming samples beyond a gap while the writer repairs it, so the
/// window has to absorb everything the writer can have in flight. Otherwise
/// every repair drop turns into another retransmission, and the repair traffic
/// competes with new data. The ACKNACK bitmap itself stays at the RTPS
/// convention of 256 bits (`ACK_BITMAP_BITS`); a deeper window only means the
/// reader can keep recording samples while an older gap is repaired.
pub const RX_WINDOW: usize = 65536;

/// Outgoing ACKNACK bitmap width. RTPS peers (and the spec's guidance) expect
/// at most 256 bits; deeper gaps are repaired over successive ACKNACKs.
pub const ACK_BITMAP_BITS: usize = 256;

const RX_WORDS: usize = RX_WINDOW / 64;

/// Circular receive window used to detect gaps and build ACKNACK bitmaps.
/// Samples older than `base` are either delivered or declared irrelevant.
pub const ReliableRxState = struct {
    base: i64 = 1,
    highest: i64 = 0,
    head: usize = 0,
    received: [RX_WORDS]u64 = [_]u64{0} ** RX_WORDS,
    count: i32 = 0,
    /// A HEARTBEAT was seen, so `highest` is the writer's advertised range.
    heartbeat_seen: bool = false,
    /// Reliable peers never skip a gap on window overflow: the writer still
    /// holds the missing samples and will retransmit them. Best-effort peers
    /// have no recovery, so the window slides past holes instead.
    reliable: bool = true,

    fn indexFor(self: *const ReliableRxState, sn: i64) ?usize {
        if (sn < self.base) return null;
        const delta = sn - self.base;
        if (delta >= RX_WINDOW) return null;
        return (self.head + @as(usize, @intCast(delta))) % RX_WINDOW;
    }

    fn isReceived(self: *const ReliableRxState, index: usize) bool {
        return (self.received[index / 64] & (@as(u64, 1) << @intCast(index % 64))) != 0;
    }

    fn setReceived(self: *ReliableRxState, index: usize, value: bool) void {
        const mask = @as(u64, 1) << @intCast(index % 64);
        if (value) {
            self.received[index / 64] |= mask;
        } else {
            self.received[index / 64] &= ~mask;
        }
    }

    fn advanceTo(self: *ReliableRxState, new_base: i64) void {
        if (new_base <= self.base) return;
        const delta = new_base - self.base;
        if (delta >= RX_WINDOW) {
            self.base = new_base;
            self.head = 0;
            @memset(&self.received, 0);
            return;
        }
        var i: usize = 0;
        while (i < @as(usize, @intCast(delta))) : (i += 1) {
            self.setReceived(self.head, false);
            self.head = (self.head + 1) % RX_WINDOW;
            self.base += 1;
        }
    }

    fn advance(self: *ReliableRxState) void {
        while (self.base <= self.highest and self.isReceived(self.head)) {
            self.setReceived(self.head, false);
            self.head = (self.head + 1) % RX_WINDOW;
            self.base += 1;
        }
    }

    /// Record a received sample. Returns false for duplicates or samples older
    /// than the window base.
    pub fn note(self: *ReliableRxState, sn: i64) bool {
        if (sn < self.base) return false;
        if (sn - self.base >= RX_WINDOW) {
            // Reliable writers keep unacknowledged samples in history, so a
            // full window means the reader is still waiting for an older gap.
            // Dropping this sample (and not moving `base`) keeps the ACKNACK
            // anchored on the gap; the sample is retransmitted once it is
            // inside the window. Best-effort peers cannot recover, so they
            // slide the window forward and accept the loss.
            if (self.reliable) return false;
            self.advanceTo(sn - RX_WINDOW + 1);
        }
        const index = self.indexFor(sn) orelse return false;
        if (self.isReceived(index)) return false;
        self.setReceived(index, true);
        if (sn > self.highest) self.highest = sn;
        self.advance();
        return true;
    }

    /// Record a best-effort sample without touching the window bitmap. The
    /// local bus delivers in order, so a sample at or below `highest` is a
    /// duplicate (or a stale pre-match copy) and a forward jump is a gap that
    /// best-effort cannot repair. This keeps same-host delivery at a few
    /// comparisons instead of a bit-set plus advance loop.
    pub fn noteBestEffort(self: *ReliableRxState, sn: i64) bool {
        if (sn <= self.highest) return false;
        self.highest = sn;
        self.base = sn + 1;
        self.head = 0;
        return true;
    }

    pub fn noteHeartbeat(self: *ReliableRxState, first: i64, last: i64) void {
        self.heartbeat_seen = true;
        if (first > self.base) self.advanceTo(first);
        if (last > self.highest) self.highest = last;
    }

    /// Declare a sequence number lost/irrelevant. Returns true when the gap
    /// was inside the receive window and got recorded.
    pub fn markGapSn(self: *ReliableRxState, sn: i64) bool {
        if (sn < self.base) return false;
        if (sn - self.base >= RX_WINDOW) self.advanceTo(sn - RX_WINDOW + 1);
        const index = self.indexFor(sn) orelse return false;
        self.setReceived(index, true);
        if (sn > self.highest) self.highest = sn;
        self.advance();
        return true;
    }

    /// Whether every sequence number in `[first, last]` has been received.
    /// Numbers below `base` were consumed contiguously (or declared
    /// irrelevant by a GAP) and count as received. Used to decide when a
    /// coherent set is complete.
    pub fn allReceivedInRange(self: *const ReliableRxState, first: i64, last: i64) bool {
        if (last < first) return true;
        var sn = @max(first, self.base);
        if (sn > last) return true;
        if (last - sn >= RX_WINDOW) return false;
        while (sn <= last) : (sn += 1) {
            const index = self.indexFor(sn) orelse return false;
            if (!self.isReceived(index)) return false;
        }
        return true;
    }

    pub fn missingSet(self: *const ReliableRxState) types.SequenceNumberSet {
        var set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(self.base));
        if (self.highest >= self.base) {
            const span = @min(self.highest - self.base + 1, @as(i64, @min(RX_WINDOW, ACK_BITMAP_BITS)));
            var i: i64 = 0;
            while (i < span) : (i += 1) {
                const index = (self.head + @as(usize, @intCast(i))) % RX_WINDOW;
                if (!self.isReceived(index)) {
                    set.add(types.SequenceNumber.fromI64(self.base + i));
                }
            }
        }
        return set;
    }

    pub fn nextCount(self: *ReliableRxState) i32 {
        return @import("../rtps/count.zig").advance(&self.count);
    }
};

test "reliable receive ACK transmission serial starts at one and wraps" {
    var state: ReliableRxState = .{};
    try std.testing.expectEqual(@as(i32, 1), state.nextCount());
    try std.testing.expectEqual(@as(i32, 2), state.nextCount());
    state.count = std.math.maxInt(i32);
    try std.testing.expectEqual(std.math.minInt(i32), state.nextCount());
}

test "reliable receive window tracks gaps and advances" {
    var state = ReliableRxState{};
    try std.testing.expect(state.note(1));
    try std.testing.expect(!state.note(1));
    try std.testing.expect(state.note(3));
    var missing = state.missingSet();
    try std.testing.expectEqual(@as(i64, 2), missing.base.toI64());
    try std.testing.expect(missing.contains(types.SequenceNumber.fromI64(2)));
    try std.testing.expect(!missing.contains(types.SequenceNumber.fromI64(3)));

    try std.testing.expect(state.markGapSn(2));
    try std.testing.expectEqual(@as(i64, 4), state.base);
    missing = state.missingSet();
    try std.testing.expectEqual(@as(u32, 0), missing.num_bits);
    // Sequence numbers below the window base were already handled.
    try std.testing.expect(!state.markGapSn(1));

    state.noteHeartbeat(5, 7);
    missing = state.missingSet();
    try std.testing.expect(missing.contains(types.SequenceNumber.fromI64(5)));
    try std.testing.expect(missing.contains(types.SequenceNumber.fromI64(6)));
    try std.testing.expect(missing.contains(types.SequenceNumber.fromI64(7)));

    // A reliable window stays anchored on the oldest gap instead of skipping
    // past it; the sample beyond the window is recovered by retransmission.
    var pinned = ReliableRxState{};
    try std.testing.expect(pinned.note(1));
    try std.testing.expect(!pinned.note(RX_WINDOW + 2));
    try std.testing.expectEqual(@as(i64, 2), pinned.base);
    try std.testing.expect(pinned.note(RX_WINDOW + 1));
    try std.testing.expectEqual(@as(i64, 2), pinned.base);
    pinned.noteHeartbeat(2, RX_WINDOW + 2);
    missing = pinned.missingSet();
    try std.testing.expectEqual(@as(i64, 2), missing.base.toI64());
    try std.testing.expectEqual(@as(u32, ACK_BITMAP_BITS), missing.num_bits);

    // Best-effort peers slide forward: no retransmission exists to fill holes.
    var best_effort = ReliableRxState{ .reliable = false };
    try std.testing.expect(best_effort.note(1));
    try std.testing.expect(best_effort.note(RX_WINDOW + 2));
    try std.testing.expectEqual(@as(i64, 3), best_effort.base);
}
