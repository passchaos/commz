//! Bounded multi-producer/multi-consumer ring (Vyukov algorithm).
//!
//! The ring stores only fixed-size handle records; payload bytes stay in the
//! block arena. Capacity must be a power of two so the index is a mask instead
//! of a division. Slots are cache-line separated by construction (48 bytes plus
//! padding from the layout) but producers and consumers contend only on the
//! head/tail counters.

const std = @import("std");
const abi = @import("../abi.zig");
const Segment = @import("segment.zig").Segment;

pub const Error = error{
    Full,
    InvalidLayout,
    Empty,
};

pub const Entry = struct {
    handle: abi.MessageHandle,
    kind: abi.MessageKind,
    flags: u32,
    timestamp_ns: u64,
};

pub const Ring = struct {
    segment: *Segment,

    pub fn init(segment: *Segment) Error!Ring {
        const header = segment.header;
        if (!std.math.isPowerOfTwo(header.ring_capacity)) return error.InvalidLayout;
        if (header.ring_offset < abi.segment_header_bytes) return error.InvalidLayout;
        return .{ .segment = segment };
    }

    pub fn capacity(self: *const Ring) u64 {
        return self.segment.header.ring_capacity;
    }

    pub fn len(self: *const Ring) u64 {
        const head = self.segment.header.ring_head.load(.acquire);
        const tail = self.segment.header.ring_tail.load(.acquire);
        return head -% tail;
    }

    /// Enqueue one entry. Returns `error.Full` without modifying the entry when
    /// the ring is full.
    pub fn tryPush(self: *Ring, entry: Entry) Error!void {
        const header = self.segment.header;
        const mask = header.ring_capacity - 1;
        var pos = header.ring_head.load(.monotonic);

        while (true) {
            const slot = &self.segment.ringSlots()[pos & mask];
            const seq = slot.seq.load(.acquire);

            if (seq == pos) {
                if (header.ring_head.cmpxchgWeak(pos, pos + 1, .release, .monotonic) == null) {
                    slot.handle = entry.handle;
                    slot.kind = @intFromEnum(entry.kind);
                    slot.flags = entry.flags;
                    slot.timestamp_ns = entry.timestamp_ns;
                    slot.seq.store(pos + 1, .release);
                    return;
                }
                pos = header.ring_head.load(.monotonic);
            } else if (seq < pos) {
                return error.Full;
            } else {
                pos = header.ring_head.load(.monotonic);
            }
        }
    }

    /// Dequeue one entry. Returns null when empty.
    pub fn tryPop(self: *Ring) ?Entry {
        const header = self.segment.header;
        const mask = header.ring_capacity - 1;
        var pos = header.ring_tail.load(.monotonic);

        while (true) {
            const slot = &self.segment.ringSlots()[pos & mask];
            const seq = slot.seq.load(.acquire);

            if (seq == pos + 1) {
                if (header.ring_tail.cmpxchgWeak(pos, pos + 1, .acquire, .monotonic) == null) {
                    const entry = Entry{
                        .handle = slot.handle,
                        .kind = std.enums.fromInt(abi.MessageKind, slot.kind) orelse .data,
                        .flags = slot.flags,
                        .timestamp_ns = slot.timestamp_ns,
                    };
                    slot.seq.store(pos + header.ring_capacity, .release);
                    return entry;
                }
                pos = header.ring_tail.load(.monotonic);
            } else if (seq <= pos) {
                return null;
            } else {
                pos = header.ring_tail.load(.monotonic);
            }
        }
    }

    pub fn reset(self: *Ring) void {
        const header = self.segment.header;
        header.ring_head.store(0, .release);
        header.ring_tail.store(0, .release);
        const slots = self.segment.ringSlots();
        var i: u64 = 0;
        while (i < header.ring_capacity) : (i += 1) {
            slots[i] = abi.RingSlot.initEmpty();
            slots[i].seq.store(i, .monotonic);
        }
    }
};

test "ring: FIFO ordering and full/empty behavior" {
    var segment = try Segment.create(.{ .name = "ring-fifo", .block_size = 256, .block_count = 8, .ring_capacity = 4 });
    defer segment.deinit();
    var ring = try Ring.init(&segment);

    try std.testing.expectEqual(@as(u64, 0), ring.len());
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        try ring.tryPush(.{
            .handle = .{ .segment_id = 1, .generation = i, .offset = 1024 + i, .length = 1 },
            .kind = .data,
            .flags = i,
            .timestamp_ns = i,
        });
    }
    try std.testing.expectEqual(@as(u64, 4), ring.len());
    try std.testing.expectError(error.Full, ring.tryPush(.{
        .handle = .{},
        .kind = .data,
        .flags = 0,
        .timestamp_ns = 0,
    }));

    i = 0;
    while (i < 4) : (i += 1) {
        const entry = ring.tryPop() orelse return error.UnexpectedEmpty;
        try std.testing.expectEqual(i, entry.flags);
        try std.testing.expectEqual(i, entry.handle.generation);
    }
    try std.testing.expectEqual(@as(?Entry, null), ring.tryPop());
}

test "ring: wraps without corrupting entries" {
    var segment = try Segment.create(.{ .name = "ring-wrap", .block_size = 256, .block_count = 8, .ring_capacity = 2 });
    defer segment.deinit();
    var ring = try Ring.init(&segment);

    var i: u32 = 0;
    while (i < 1000) : (i += 1) {
        try ring.tryPush(.{
            .handle = .{ .segment_id = 1, .generation = i, .offset = 1024, .length = 0 },
            .kind = .data,
            .flags = i,
            .timestamp_ns = i,
        });
        const entry = ring.tryPop() orelse return error.UnexpectedEmpty;
        try std.testing.expectEqual(i, entry.flags);
    }
}
