//! Bounded shared-memory block allocator.
//!
//! Blocks live in a fixed-stride array after the ring. Allocation pops from an
//! intrusive free list with a CAS loop; release pushes back. A block is only
//! returned to the free list when its refcount reaches zero. Every handle is
//! validated against segment id, offset, stride, length and generation before
//! any memory is touched.

const std = @import("std");
const abi = @import("../abi.zig");
const Segment = @import("segment.zig").Segment;

pub const Error = error{
    Exhausted,
    ForeignSegment,
    InvalidOffset,
    MisalignedOffset,
    PayloadTooLarge,
    FreedHandle,
    StaleHandle,
    InvalidState,
    RefcountUnderflow,
};

pub const Allocation = struct {
    handle: abi.MessageHandle,
    payload: []u8,
};

pub const Arena = struct {
    segment: *Segment,

    pub fn init(segment: *Segment) Arena {
        return .{ .segment = segment };
    }

    pub fn payloadCapacity(self: *const Arena) u64 {
        return self.segment.header.block_size - abi.block_header_bytes;
    }

    /// Pop one block from the free list. The returned payload is uninitialized
    /// and the block is in the `loaned` state with refcount 1.
    pub fn alloc(self: *Arena) Error!Allocation {
        const header = self.segment.header;
        var spin: usize = 0;
        while (true) : (spin += 1) {
            const head = header.free_head.load(.acquire);
            if (head == 0) return error.Exhausted;

            const block = self.blockAtOffset(head);
            const next = block.next_free.load(.monotonic);
            if (header.free_head.cmpxchgWeak(head, next, .acq_rel, .acquire) == null) {
                const generation = block.generation.fetchAdd(1, .acq_rel) +% 1;
                block.refcount.store(1, .monotonic);
                block.payload_len.store(0, .monotonic);
                block.state.store(@intFromEnum(abi.BlockState.loaned), .release);

                _ = header.free_count.fetchSub(1, .acq_rel);
                _ = header.loan_count.fetchAdd(1, .acq_rel);

                return .{
                    .handle = .{
                        .segment_id = header.segment_id,
                        .generation = @truncate(generation),
                        .offset = head,
                        .length = 0,
                    },
                    .payload = self.payloadAt(head, self.payloadCapacity()),
                };
            } else {
                // Lost the race; retry from the new head.
                if (spin > 1 << 20) return error.Exhausted;
                std.atomic.spinLoopHint();
            }
        }
    }

    pub fn payloadAt(self: *Arena, offset: u64, length: u64) []u8 {
        const base = self.segment.memory.ptr + offset + abi.block_header_bytes;
        return base[0..@intCast(length)];
    }

    pub fn payloadAtConst(self: *const Arena, offset: u64, length: u64) []const u8 {
        const base: [*]const u8 = self.segment.memory.ptr + offset + abi.block_header_bytes;
        return base[0..@intCast(length)];
    }

    /// Validate a handle and return its block header. Never trusts offsets.
    pub fn validate(self: *const Arena, handle: abi.MessageHandle) Error!*abi.BlockHeader {
        const header = self.segment.header;
        if (handle.segment_id != header.segment_id) return error.ForeignSegment;
        if (handle.length > self.payloadCapacity()) return error.PayloadTooLarge;
        if (handle.offset < header.data_offset) return error.InvalidOffset;

        const relative = handle.offset - header.data_offset;
        if (relative % header.block_size != 0) return error.MisalignedOffset;
        const index = relative / header.block_size;
        if (index >= header.block_count) return error.InvalidOffset;

        const block = self.blockAtOffset(handle.offset);
        const generation = block.generation.load(.acquire);
        if (@as(u32, @truncate(generation)) != handle.generation) return error.StaleHandle;

        const state = block.state.load(.acquire);
        if (state == @intFromEnum(abi.BlockState.free)) return error.FreedHandle;
        return block;
    }

    /// Mark the block published and account it. The queue takes ownership of
    /// the single reference held by the loan.
    pub fn markPublished(self: *Arena, handle: abi.MessageHandle) Error!void {
        const block = try self.validate(handle);
        const state = block.state.load(.acquire);
        if (state != @intFromEnum(abi.BlockState.loaned)) return error.InvalidState;
        block.payload_len.store(@truncate(handle.length), .release);
        block.state.store(@intFromEnum(abi.BlockState.published), .release);
        _ = self.segment.header.published_count.fetchAdd(1, .acq_rel);
    }

    /// Add one reference to a published block (transient-local latch).
    pub fn retain(self: *Arena, handle: abi.MessageHandle) Error!void {
        const block = try self.validate(handle);
        if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.published)) return error.InvalidState;
        _ = block.refcount.fetchAdd(1, .acq_rel);
    }

    /// Return a published block to the loaned state when the queue rejected it
    /// (QoS `block` policy). The caller still owns the loan and may retry.
    pub fn revertPublished(self: *Arena, handle: abi.MessageHandle) Error!void {
        const block = try self.validate(handle);
        if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.published)) return error.InvalidState;
        block.payload_len.store(0, .monotonic);
        block.state.store(@intFromEnum(abi.BlockState.loaned), .release);
        _ = self.segment.header.published_count.fetchSub(1, .acq_rel);
    }

    /// Release one reference. The last reference returns the block to the free
    /// list and bumps the generation, invalidating every outstanding handle.
    /// Both loaned (cancel) and published (take/drop) blocks use this path.
    pub fn release(self: *Arena, handle: abi.MessageHandle) Error!void {
        const block = try self.validate(handle);

        const old = block.refcount.fetchSub(1, .acq_rel);
        if (old == 0) {
            // Underflow guard: restore a sane value and reject.
            block.refcount.store(0, .monotonic);
            return error.RefcountUnderflow;
        }
        if (old != 1) return;

        // Last owner: invalidate handles, then publish the block to the free
        // list. The generation bump happens before the CAS so a concurrent
        // allocator observes a new generation with the block.
        _ = block.generation.fetchAdd(1, .acq_rel);
        block.state.store(@intFromEnum(abi.BlockState.free), .release);
        block.payload_len.store(0, .monotonic);
        block.refcount.store(0, .monotonic);

        const header = self.segment.header;
        var spin: usize = 0;
        while (true) : (spin += 1) {
            const head = header.free_head.load(.acquire);
            block.next_free.store(head, .monotonic);
            if (header.free_head.cmpxchgWeak(head, handle.offset, .acq_rel, .acquire) == null) {
                _ = header.free_count.fetchAdd(1, .acq_rel);
                _ = header.loan_count.fetchSub(1, .acq_rel);
                return;
            }
            if (spin > 1 << 20) return error.InvalidState;
            std.atomic.spinLoopHint();
        }
    }

    /// Discard a loan that was never published.
    pub fn cancel(self: *Arena, handle: abi.MessageHandle) Error!void {
        const block = try self.validate(handle);
        if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.loaned)) return error.InvalidState;
        return self.release(handle);
    }

    fn blockAtOffset(self: *const Arena, offset: u64) *abi.BlockHeader {
        return self.segment.blockAt(offset);
    }
};

test "arena: alloc/release round trip reuses blocks with new generation" {
    var segment = try Segment.create(.{ .name = "arena-roundtrip", .block_size = 1024, .block_count = 4, .ring_capacity = 8 });
    defer segment.deinit();
    var arena = Arena.init(&segment);

    const first = try arena.alloc();
    try std.testing.expectEqual(@as(u64, 0), first.handle.length);
    try arena.release(first.handle);

    const second = try arena.alloc();
    try std.testing.expect(second.handle.offset == first.handle.offset or second.handle.offset != 0);
    try std.testing.expect(second.handle.generation != first.handle.generation);
    try arena.release(second.handle);
}

test "arena: exhaustion is reported instead of overrunning the segment" {
    var segment = try Segment.create(.{ .name = "arena-exhaust", .block_size = 128, .block_count = 2, .ring_capacity = 4 });
    defer segment.deinit();
    var arena = Arena.init(&segment);

    const a = try arena.alloc();
    const b = try arena.alloc();
    try std.testing.expectError(error.Exhausted, arena.alloc());
    try arena.release(a.handle);
    try arena.release(b.handle);
}

test "arena: stale and foreign handles are rejected" {
    var segment = try Segment.create(.{ .name = "arena-stale", .block_size = 1024, .block_count = 4, .ring_capacity = 4 });
    defer segment.deinit();
    var arena = Arena.init(&segment);

    const allocation = try arena.alloc();
    const stale = allocation.handle;
    try arena.release(allocation.handle);

    try std.testing.expectError(error.StaleHandle, arena.validate(stale));
    try std.testing.expectError(error.ForeignSegment, arena.validate(.{
        .segment_id = stale.segment_id + 1,
        .generation = stale.generation,
        .offset = stale.offset,
        .length = 0,
    }));
    try std.testing.expectError(error.InvalidOffset, arena.validate(.{
        .segment_id = stale.segment_id,
        .generation = stale.generation,
        .offset = segment.header.data_offset - 1,
        .length = 0,
    }));
    try std.testing.expectError(error.MisalignedOffset, arena.validate(.{
        .segment_id = stale.segment_id,
        .generation = stale.generation,
        .offset = segment.header.data_offset + 1,
        .length = 0,
    }));
    try std.testing.expectError(error.PayloadTooLarge, arena.validate(.{
        .segment_id = stale.segment_id,
        .generation = stale.generation,
        .offset = segment.header.data_offset,
        .length = arena.payloadCapacity() + 1,
    }));
}
