//! Bounded multi-producer/multi-consumer ring (Vyukov algorithm).
//!
//! The ring stores only fixed-size handle records; payload bytes stay in the
//! block arena. Capacity must be a power of two so the index is a mask instead
//! of a division. Slots are one cache line each, and topics created with the
//! `spsc` flag use a CAS-free single-producer/single-consumer fast path.

const std = @import("std");
const abi = @import("../abi.zig");
const Segment = @import("segment.zig").Segment;

pub const Error = error{
    Full,
    InvalidLayout,
    Empty,
};

pub const Entry = struct {
    handle: abi.MessageHandle = .{},
    kind: abi.MessageKind,
    flags: u32,
    timestamp_ns: u64,
    /// Inline payload length. Zero for block-backed entries.
    length: u32 = 0,
    /// Inline payload storage; only meaningful when `kind == .inline_payload`.
    inline_bytes: [abi.inline_payload_capacity]u8 = [_]u8{0} ** abi.inline_payload_capacity,
};

pub const Ring = struct {
    segment: *Segment,
    header: *abi.SegmentHeader,
    slots: [*]abi.RingSlot,
    ring_capacity: u64,
    mask: u64,
    spsc: bool,
    /// Compact cached ring: each 64-byte slot holds two handles and the
    /// logical head/tail positions count handles, not slots.
    compact: bool,

    pub fn init(segment: *Segment) Error!Ring {
        const header = segment.header;
        if (!std.math.isPowerOfTwo(header.ring_capacity)) return error.InvalidLayout;
        if (header.ring_offset < abi.segment_header_bytes) return error.InvalidLayout;
        return .{
            .segment = segment,
            .header = header,
            .slots = segment.ringSlots(),
            .ring_capacity = header.ring_capacity,
            .mask = header.ring_capacity - 1,
            .spsc = header.flags & abi.Flags.spsc != 0,
            .compact = header.flags & abi.Flags.compact_ring != 0,
        };
    }

    pub fn capacity(self: *const Ring) u64 {
        return self.logicalCapacity();
    }

    /// Number of logical entries the ring can hold. Compact slots hold two
    /// handles each, so the logical capacity is twice the slot count.
    pub fn logicalCapacity(self: *const Ring) u64 {
        return if (self.compact) self.ring_capacity * 2 else self.ring_capacity;
    }

    /// Handle address for a compact ring position. The whole 64-byte slot is
    /// reinterpreted as two handles (the sequence/metadata words are unused in
    /// compact mode); the second handle ends at byte 48, leaving 16 bytes.
    fn compactHandle(self: *Ring, pos: u64) *abi.MessageHandle {
        const slot = &self.slots[(pos >> 1) & self.mask];
        const handles: *[2]abi.MessageHandle = @ptrCast(slot);
        return &handles[pos & 1];
    }

    pub fn writeCompactHandle(self: *Ring, pos: u64, handle: abi.MessageHandle) void {
        self.compactHandle(pos).* = handle;
    }

    pub fn readCompactHandle(self: *Ring, pos: u64) abi.MessageHandle {
        return self.compactHandle(pos).*;
    }

    pub fn len(self: *const Ring) u64 {
        const head = self.header.ring_head.load(.acquire);
        const tail = self.header.ring_tail.load(.acquire);
        return head -% tail;
    }

    fn writeSlot(slot: *abi.RingSlot, entry: *const Entry) void {
        slot.kind = @intFromEnum(entry.kind);
        slot.flags = entry.flags;
        slot.timestamp_ns = entry.timestamp_ns;
        slot.length = entry.length;
        if (entry.kind == .inline_payload) {
            const length = @min(entry.length, abi.inline_payload_capacity);
            @memcpy(slot.payload.inline_bytes[0..length], entry.inline_bytes[0..length]);
        } else {
            slot.payload.handle = entry.handle;
        }
    }

    fn readSlot(slot: *const abi.RingSlot) Entry {
        const kind = std.enums.fromInt(abi.MessageKind, slot.kind) orelse .data;
        const length = if (kind == .inline_payload) @min(slot.length, abi.inline_payload_capacity) else 0;
        var inline_bytes: [abi.inline_payload_capacity]u8 = undefined;
        if (kind == .inline_payload) {
            @memcpy(inline_bytes[0..length], slot.payload.inline_bytes[0..length]);
        }
        return .{
            .handle = if (kind == .inline_payload) .{} else slot.payload.handle,
            .kind = kind,
            .flags = slot.flags,
            .timestamp_ns = slot.timestamp_ns,
            .length = length,
            .inline_bytes = inline_bytes,
        };
    }

    /// Write a slot at a producer-owned position without touching the
    /// sequence word. Used by the cached-index SPSC path, where the ring head
    /// store is the publication signal.
    pub fn writeEntryAt(self: *Ring, pos: u64, entry: *const Entry) void {
        if (self.compact) {
            self.writeCompactHandle(pos, entry.handle);
            return;
        }
        writeSlot(&self.slots[pos & self.mask], entry);
    }

    /// Read a slot at a consumer-owned position without touching the sequence
    /// word. The caller has already observed the producer's head store.
    pub fn readEntryAt(self: *Ring, pos: u64) Entry {
        if (self.compact) {
            return .{
                .handle = self.readCompactHandle(pos),
                .kind = .data,
                .flags = 0,
                .timestamp_ns = 0,
            };
        }
        return readSlot(&self.slots[pos & self.mask]);
    }

    /// Enqueue one entry. Returns `error.Full` without modifying the entry when
    /// the ring is full.
    pub fn tryPush(self: *Ring, entry: *const Entry) Error!void {
        const header = self.header;
        const mask = self.mask;

        // SPSC fast path: the producer is the only writer of `ring_head`, so
        // the CAS can be replaced by a release store.
        if (self.spsc) {
            const pos = header.ring_head.load(.monotonic);
            const slot = &self.slots[pos & mask];
            if (slot.seq.load(.acquire) != pos) return error.Full;
            writeSlot(slot, entry);
            slot.seq.store(pos + 1, .release);
            header.ring_head.store(pos + 1, .release);
            return;
        }

        var pos = header.ring_head.load(.monotonic);

        while (true) {
            const slot = &self.slots[pos & mask];
            const seq = slot.seq.load(.acquire);

            if (seq == pos) {
                if (header.ring_head.cmpxchgWeak(pos, pos + 1, .release, .monotonic) == null) {
                    writeSlot(slot, entry);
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
        const header = self.header;
        const mask = self.mask;

        // SPSC fast path: the consumer is the only writer of `ring_tail`.
        if (self.spsc) {
            const pos = header.ring_tail.load(.monotonic);
            const slot = &self.slots[pos & mask];
            if (slot.seq.load(.acquire) != pos + 1) return null;
            const entry = readSlot(slot);
            slot.seq.store(pos + self.ring_capacity, .release);
            header.ring_tail.store(pos + 1, .release);
            return entry;
        }

        var pos = header.ring_tail.load(.monotonic);

        while (true) {
            const slot = &self.slots[pos & mask];
            const seq = slot.seq.load(.acquire);

            if (seq == pos + 1) {
                if (header.ring_tail.cmpxchgWeak(pos, pos + 1, .acquire, .monotonic) == null) {
                    const entry = readSlot(slot);
                    slot.seq.store(pos + self.ring_capacity, .release);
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

    /// Enqueue as many entries as fit. The SPSC path updates the ring head
    /// once for the whole batch.
    pub fn tryPushBatch(self: *Ring, entries: []const Entry) usize {
        if (entries.len == 0) return 0;
        const header = self.header;
        const mask = self.mask;

        if (self.spsc) {
            var pos = header.ring_head.load(.monotonic);
            var pushed: usize = 0;
            while (pushed < entries.len) {
                const slot = &self.slots[pos & mask];
                if (slot.seq.load(.acquire) != pos) break;
                writeSlot(slot, &entries[pushed]);
                slot.seq.store(pos + 1, .release);
                pos += 1;
                pushed += 1;
            }
            if (pushed > 0) header.ring_head.store(pos, .release);
            return pushed;
        }

        // MPMC: reserve `n` slots with one head CAS, then publish each slot.
        var pos = header.ring_head.load(.monotonic);
        while (true) {
            var n: usize = 0;
            while (n < entries.len) {
                const sequence = pos + @as(u64, @intCast(n));
                const slot = &self.slots[sequence & mask];
                if (slot.seq.load(.acquire) != sequence) break;
                n += 1;
            }
            if (n == 0) return 0;

            const new_pos = pos + @as(u64, @intCast(n));
            if (header.ring_head.cmpxchgWeak(pos, new_pos, .acq_rel, .monotonic) == null) {
                var index: usize = 0;
                while (index < n) : (index += 1) {
                    const sequence = pos + @as(u64, @intCast(index));
                    const slot = &self.slots[sequence & mask];
                    writeSlot(slot, &entries[index]);
                    slot.seq.store(sequence + 1, .release);
                }
                return n;
            }
            pos = header.ring_head.load(.monotonic);
        }
    }

    /// Dequeue as many entries as fit. The SPSC path updates the ring tail once
    /// for the whole batch.
    pub fn tryPopBatch(self: *Ring, out: []Entry) usize {
        if (out.len == 0) return 0;
        const header = self.header;
        const mask = self.mask;

        if (self.spsc) {
            var pos = header.ring_tail.load(.monotonic);
            var popped: usize = 0;
            while (popped < out.len) {
                const slot = &self.slots[pos & mask];
                if (slot.seq.load(.acquire) != pos + 1) break;
                out[popped] = readSlot(slot);
                slot.seq.store(pos + self.ring_capacity, .release);
                pos += 1;
                popped += 1;
            }
            if (popped > 0) header.ring_tail.store(pos, .release);
            return popped;
        }

        // MPMC: reserve `n` ready slots with one tail CAS, then read each slot.
        // This replaces one CAS per entry with one CAS per batch.
        var pos = header.ring_tail.load(.monotonic);
        while (true) {
            var n: usize = 0;
            while (n < out.len) {
                const sequence = pos + @as(u64, @intCast(n));
                const slot = &self.slots[sequence & mask];
                if (slot.seq.load(.acquire) != sequence + 1) break;
                n += 1;
            }
            if (n == 0) return 0;

            const new_pos = pos + @as(u64, @intCast(n));
            if (header.ring_tail.cmpxchgWeak(pos, new_pos, .acquire, .monotonic) == null) {
                var index: usize = 0;
                while (index < n) : (index += 1) {
                    const sequence = pos + @as(u64, @intCast(index));
                    const slot = &self.slots[sequence & mask];
                    out[index] = readSlot(slot);
                    slot.seq.store(sequence + self.ring_capacity, .release);
                }
                return n;
            }
            pos = header.ring_tail.load(.monotonic);
        }
    }

    /// Enqueue block entries directly from handles. SPSC writes the slots
    /// without an intermediate `Entry` array; MPMC falls back to the generic
    /// batch path. `clear_metadata` rewrites the inline kind/length fields for
    /// topics that also publish inline samples into the same ring; block-only
    /// topics skip those stores.
    pub fn tryPushBlockBatch(
        self: *Ring,
        handles: []const abi.MessageHandle,
        timestamp_ns: u64,
        clear_metadata: bool,
        write_timestamp: bool,
    ) usize {
        if (handles.len == 0) return 0;
        const header = self.header;
        const mask = self.mask;

        if (self.spsc) {
            var pos = header.ring_head.load(.monotonic);
            var pushed: usize = 0;
            while (pushed < handles.len) {
                const slot = &self.slots[pos & mask];
                if (slot.seq.load(.acquire) != pos) break;
                if (clear_metadata) {
                    slot.kind = @intFromEnum(abi.MessageKind.data);
                    slot.flags = 0;
                    slot.length = 0;
                }
                if (write_timestamp) slot.timestamp_ns = timestamp_ns;
                slot.payload.handle = handles[pushed];
                slot.seq.store(pos + 1, .release);
                pos += 1;
                pushed += 1;
            }
            if (pushed > 0) header.ring_head.store(pos, .release);
            return pushed;
        }

        // MPMC: reserve a run of ready slots with one head CAS, then write
        // only the fields the block pop path reads.
        var pos = header.ring_head.load(.monotonic);
        while (true) {
            var n: usize = 0;
            while (n < handles.len) {
                const sequence = pos + @as(u64, @intCast(n));
                const slot = &self.slots[sequence & mask];
                if (slot.seq.load(.acquire) != sequence) break;
                n += 1;
            }
            if (n == 0) return 0;

            const new_pos = pos + @as(u64, @intCast(n));
            if (header.ring_head.cmpxchgWeak(pos, new_pos, .acq_rel, .monotonic) == null) {
                var index: usize = 0;
                while (index < n) : (index += 1) {
                    const sequence = pos + @as(u64, @intCast(index));
                    const slot = &self.slots[sequence & mask];
                    if (clear_metadata) {
                        slot.kind = @intFromEnum(abi.MessageKind.data);
                        slot.flags = 0;
                        slot.length = 0;
                    }
                    if (write_timestamp) slot.timestamp_ns = timestamp_ns;
                    slot.payload.handle = handles[index];
                    slot.seq.store(sequence + 1, .release);
                }
                return n;
            }
            pos = header.ring_head.load(.monotonic);
        }
    }

    /// Dequeue block entries directly into handles and timestamps. SPSC reads
    /// the slots without an intermediate `Entry` array; MPMC falls back to the
    /// generic batch path.
    pub fn tryPopBlockBatch(
        self: *Ring,
        handles: []abi.MessageHandle,
        timestamps: []u64,
        read_timestamp: bool,
    ) usize {
        const limit = @min(handles.len, timestamps.len);
        if (limit == 0) return 0;
        const header = self.header;
        const mask = self.mask;

        if (self.spsc) {
            var pos = header.ring_tail.load(.monotonic);
            var popped: usize = 0;
            while (popped < limit) {
                const slot = &self.slots[pos & mask];
                if (slot.seq.load(.acquire) != pos + 1) break;
                handles[popped] = slot.payload.handle;
                if (read_timestamp) timestamps[popped] = slot.timestamp_ns;
                slot.seq.store(pos + self.ring_capacity, .release);
                pos += 1;
                popped += 1;
            }
            if (popped > 0) header.ring_tail.store(pos, .release);
            return popped;
        }

        // MPMC: reserve a run of ready slots with one tail CAS, then read
        // only the handle/timestamp the block path needs.
        var pos = header.ring_tail.load(.monotonic);
        while (true) {
            var n: usize = 0;
            while (n < limit) {
                const sequence = pos + @as(u64, @intCast(n));
                const slot = &self.slots[sequence & mask];
                if (slot.seq.load(.acquire) != sequence + 1) break;
                n += 1;
            }
            if (n == 0) return 0;

            const new_pos = pos + @as(u64, @intCast(n));
            if (header.ring_tail.cmpxchgWeak(pos, new_pos, .acquire, .monotonic) == null) {
                var index: usize = 0;
                while (index < n) : (index += 1) {
                    const sequence = pos + @as(u64, @intCast(index));
                    const slot = &self.slots[sequence & mask];
                    handles[index] = slot.payload.handle;
                    if (read_timestamp) timestamps[index] = slot.timestamp_ns;
                    slot.seq.store(sequence + self.ring_capacity, .release);
                }
                return n;
            }
            pos = header.ring_tail.load(.monotonic);
        }
    }

    /// Release a reserved MPMC pop run so producers can reuse the slots. Used
    /// by fused block takes that copy the handle before validating it.
    pub fn releasePopRun(self: *Ring, pos: u64, from: usize, to: usize) void {
        const mask = self.mask;
        var index = from;
        while (index < to) : (index += 1) {
            const sequence = pos + @as(u64, @intCast(index));
            self.slots[sequence & mask].seq.store(sequence + self.ring_capacity, .release);
        }
    }

    pub fn reset(self: *Ring) void {
        const header = self.header;
        header.generation +%= 1;
        if (header.generation == 0) header.generation = 1;
        header.ring_head.store(0, .release);
        header.ring_tail.store(0, .release);
        var i: u64 = 0;
        while (i < self.ring_capacity) : (i += 1) {
            self.slots[i] = abi.RingSlot.initEmpty();
            self.slots[i].seq.store(i, .monotonic);
        }
    }
};

test "ring: mpmc batch push and pop" {
    var segment = try Segment.create(.{
        .name = "ring-mpmc-batch",
        .block_size = 256,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer segment.deinit();
    var ring = try Ring.init(&segment);
    try std.testing.expect(!ring.spsc);

    var entries: [4]Entry = undefined;
    for (&entries, 0..) |*entry, index| {
        entry.* = .{
            .handle = .{ .segment_id = 1, .generation = @intCast(index), .offset = 1024 + index, .length = 1 },
            .kind = .data,
            .flags = @intCast(index),
            .timestamp_ns = index,
        };
    }
    try std.testing.expectEqual(@as(usize, 4), ring.tryPushBatch(&entries));

    var out: [4]Entry = undefined;
    try std.testing.expectEqual(@as(usize, 4), ring.tryPopBatch(&out));
    for (out, 0..) |entry, index| {
        try std.testing.expectEqual(@as(u32, @intCast(index)), entry.flags);
    }
    try std.testing.expectEqual(@as(?Entry, null), ring.tryPop());
}

test "ring: inline entry round trip" {
    var segment = try Segment.create(.{
        .name = "ring-inline",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
    });
    defer segment.deinit();
    var ring = try Ring.init(&segment);

    var entry = Entry{
        .kind = .inline_payload,
        .flags = 7,
        .timestamp_ns = 9,
        .length = 5,
    };
    @memcpy(entry.inline_bytes[0..5], "hello");
    try ring.tryPush(&entry);

    const popped = ring.tryPop().?;
    try std.testing.expectEqual(abi.MessageKind.inline_payload, popped.kind);
    try std.testing.expectEqual(@as(u32, 5), popped.length);
    try std.testing.expectEqualStrings("hello", popped.inline_bytes[0..5]);
}

test "ring: spsc fast path preserves FIFO and full/empty behavior" {
    var segment = try Segment.create(.{
        .name = "ring-spsc",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
    });
    defer segment.deinit();
    var ring = try Ring.init(&segment);
    try std.testing.expect(ring.spsc);

    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        try ring.tryPush(&.{
            .handle = .{ .segment_id = 1, .generation = i, .offset = 1024 + i, .length = 1 },
            .kind = .data,
            .flags = i,
            .timestamp_ns = i,
        });
    }
    try std.testing.expectError(error.Full, ring.tryPush(&.{
        .handle = .{},
        .kind = .data,
        .flags = 0,
        .timestamp_ns = 0,
    }));

    i = 0;
    while (i < 4) : (i += 1) {
        const entry = ring.tryPop() orelse return error.UnexpectedEmpty;
        try std.testing.expectEqual(i, entry.flags);
    }
    try std.testing.expectEqual(@as(?Entry, null), ring.tryPop());
}

test "ring: FIFO ordering and full/empty behavior" {
    var segment = try Segment.create(.{ .name = "ring-fifo", .block_size = 256, .block_count = 8, .ring_capacity = 4 });
    defer segment.deinit();
    var ring = try Ring.init(&segment);

    try std.testing.expectEqual(@as(u64, 0), ring.len());
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        try ring.tryPush(&.{
            .handle = .{ .segment_id = 1, .generation = i, .offset = 1024 + i, .length = 1 },
            .kind = .data,
            .flags = i,
            .timestamp_ns = i,
        });
    }
    try std.testing.expectEqual(@as(u64, 4), ring.len());
    try std.testing.expectError(error.Full, ring.tryPush(&.{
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
        try ring.tryPush(&.{
            .handle = .{ .segment_id = 1, .generation = i, .offset = 1024, .length = 0 },
            .kind = .data,
            .flags = i,
            .timestamp_ns = i,
        });
        const entry = ring.tryPop() orelse return error.UnexpectedEmpty;
        try std.testing.expectEqual(i, entry.flags);
    }
}
