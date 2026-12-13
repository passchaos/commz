//! Bounded shared-memory block allocator.
//!
//! Blocks live in a fixed-stride array after the ring. Allocation pops from an
//! intrusive free list with a CAS loop; release pushes back. A block is only
//! returned to the free list when its refcount reaches zero. Every handle is
//! validated against segment id, offset, stride, length and generation before
//! any memory is touched.

const std = @import("std");
const epoch = @import("generation.zig");
const abi = @import("../abi.zig");
const Segment = @import("segment.zig").Segment;
const ownership_mod = @import("ownership.zig");
const operation = @import("operation.zig");
const direct_runtime = @import("direct_runtime.zig");
const direct_owner = @import("direct_ownership.zig");
const platform = @import("../platform.zig");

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
} || operation.Error || epoch.Error;

pub const Allocation = struct {
    handle: abi.MessageHandle,
    payload: []u8,
    /// Block header for the allocation; lets the publisher skip re-validation.
    block: *abi.BlockHeader,
};

pub const Arena = struct {
    segment: *Segment,
    header: *abi.SegmentHeader,
    segment_id: u32,
    recoverable: bool = false,
    data_offset: u64,
    block_size: u64,
    block_bytes: u64,
    payload_capacity: u64,
    /// Offset of the application payload inside a block (block header + user
    /// header, rounded to the configured alignment).
    payload_offset: u64,
    /// Application user-header bytes after the block header.
    user_header_bytes: u64,
    /// Compact free-list slots (volatile topics). The SPSC path uses the
    /// packed 8-byte `free_entries` view; the MPMC path uses the 16-byte
    /// `free_slots` ring.
    free_slots: [*]abi.FreeSlot,
    free_entries: [*]u64,
    free_list_capacity: u64,
    free_list_mask: u64,
    block_count: u64,
    /// Contiguous per-block generations for flat SPSC topics.
    generations: [*]u32,
    block_is_pow2: bool,
    block_shift: u6,
    /// Reciprocal for non-power-of-two block indexing. Valid block offsets are
    /// exact multiples of `block_size`, so `(relative * reciprocal) >> 64`
    /// returns the block index without a division.
    block_reciprocal: u64 = 0,
    spsc: bool,
    /// True when the producer never writes the block header on publish; the
    /// ring slot is the publication signal.
    flat: bool = false,
    /// Whether `validate` checks the block state. False for flat and direct
    /// modes, where the state is not the publication signal.
    check_state: bool = true,
    /// True when the topic never retains blocks (non-transient-local). Release
    /// can then skip the refcount RMW and store zero directly.
    single_ref: bool = false,
    /// Opt-in fast path for topics that are never shared with another process:
    /// the flat SPSC generation check is skipped until `markShared` runs. The
    /// generation array is still bumped on release, so the check comes back the
    /// moment the segment becomes cross-process. Only set this through
    /// `Topic.CreateConfig.trusted_local`; attached topics always validate.
    trusted_local: bool = false,
    /// SPSC producer ownership is local to the arena. The shared direct
    /// block remains free until publish, but only one loan may own it.
    direct_loan_generation: ?u32 = null,
    recover_direct: bool = false,
    direct_actor: ?direct_owner.Actor = null,
    direct_retries: u32 = 0,
    /// A failed loan CAS means the consumer still owns the block; poll
    /// read-only until it releases so repeated failed CASes do not keep
    /// stealing the line. Reset after a successful loan.
    direct_poll: bool = false,
    last_direct_reap_ns: u64 = 0,

    pub fn init(segment: *Segment) Arena {
        const header = segment.header;
        const capacity = abi.Layout.freeListCapacity(header.block_count);
        const flat = header.flags & abi.Flags.flat_free != 0;
        const spsc = header.flags & abi.Flags.spsc != 0;
        const block_is_pow2 = std.math.isPowerOfTwo(header.block_size);
        const payload_offset = std.mem.alignForward(
            u64,
            @as(u64, abi.block_header_bytes) + header.user_header_bytes,
            header.payload_alignment,
        );
        return .{
            .segment = segment,
            .header = header,
            .segment_id = header.segment_id,
            .recoverable = header.flags & abi.Flags.recover_borrowers != 0,
            .recover_direct = header.flags & abi.Flags.recover_direct != 0,
            .data_offset = header.data_offset,
            .block_size = header.block_size,
            .block_bytes = header.block_count * header.block_size,
            .payload_capacity = header.block_size - payload_offset,
            .payload_offset = payload_offset,
            .user_header_bytes = header.user_header_bytes,
            .free_slots = segment.freeSlots(),
            .free_entries = segment.freeEntries(),
            .free_list_capacity = capacity,
            .free_list_mask = capacity - 1,
            .block_count = header.block_count,
            .generations = segment.generations(),
            .block_is_pow2 = block_is_pow2,
            .block_shift = if (block_is_pow2) @intCast(@ctz(header.block_size)) else 0,
            .block_reciprocal = if (block_is_pow2)
                0
            else
                @intCast(((@as(u128, 1) << 64) / header.block_size) + 1),
            .spsc = spsc,
            .flat = flat,
            .check_state = !flat and (header.flags & abi.Flags.direct == 0),
        };
    }

    pub fn blockAtIndex(self: *const Arena, index: u64) Error!*abi.BlockHeader {
        if (index >= self.block_count) return error.InvalidOffset;
        return self.blockAtOffset(self.data_offset + index * self.block_size);
    }

    pub fn references(block: *abi.BlockHeader) *ownership_mod.References {
        return @ptrCast(@alignCast(&block.refcount));
    }

    pub fn loadState(self: *const Arena, block: *abi.BlockHeader) u32 {
        if (self.recover_direct) return @intFromEnum((direct_owner.decode(direct_runtime.word(block).load(.acquire)) catch return std.math.maxInt(u32)).state);
        if (self.recoverable) return @intFromEnum(references(block).state());
        return block.state.load(.acquire);
    }

    fn initializeLoan(self: *Arena, block: *abi.BlockHeader) void {
        if (self.recoverable) {
            references(block).initLoan();
        } else {
            if (!self.single_ref) block.refcount.store(1, .monotonic);
            block.state.store(@intFromEnum(abi.BlockState.loaned), .release);
        }
    }

    fn markFree(self: *Arena, block: *abi.BlockHeader) void {
        if (self.recoverable) {
            references(block).value.store(0, .release);
        } else {
            block.state.store(@intFromEnum(abi.BlockState.free), .release);
            if (!self.single_ref) block.refcount.store(0, .monotonic);
        }
    }

    /// Block index for an offset relative to the data region. The hot flat
    /// paths use a shift for power-of-two block sizes.
    fn blockIndex(self: *const Arena, relative: u64) u64 {
        if (self.block_is_pow2) return relative >> self.block_shift;
        return @intCast((@as(u128, relative) * self.block_reciprocal) >> 64);
    }

    /// Block index for a validated block pointer. Release paths use this so a
    /// forged handle offset cannot index outside the generation array.
    fn blockIndexFromPtr(self: *const Arena, block: *abi.BlockHeader) u64 {
        const relative = @intFromPtr(block) - @intFromPtr(self.segment.memory.ptr) - self.data_offset;
        return self.blockIndex(relative);
    }

    pub fn payloadCapacity(self: *const Arena) u64 {
        return self.payload_capacity;
    }

    /// Pop one block from the free list. The returned payload is uninitialized
    /// and the block is in the `loaned` state with refcount 1.
    pub fn alloc(self: *Arena) Error!Allocation {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        if (epoch.exhausted(self.header)) return error.GenerationExhausted;
        if (self.header.flags & abi.Flags.direct != 0) return self.allocDirect();
        if (self.flat) {
            var one: [1]Allocation = undefined;
            if (self.allocFlat(&one) == 0) return error.Exhausted;
            return one[0];
        }
        const header = self.header;

        // Single-slot fast path: no free-list indirection and no free-list
        // CAS. Useful for low-latency ping-pong topics.
        if (header.block_count == 1) {
            const offset = header.data_offset;
            const block = self.blockAtOffset(offset);
            if (self.recoverable) {
                if (!references(block).claimLoan()) return error.Exhausted;
            } else if (header.flags & abi.Flags.spsc != 0) {
                // SPSC: this thread is the only allocator. The consumer only
                // writes `free` after it has taken a published block.
                if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.free)) {
                    return error.Exhausted;
                }
                block.state.store(@intFromEnum(abi.BlockState.loaned), .release);
            } else if (block.state.cmpxchgWeak(
                @intFromEnum(abi.BlockState.free),
                @intFromEnum(abi.BlockState.loaned),
                .acq_rel,
                .acquire,
            ) != null) {
                return error.Exhausted;
            }

            // The generation was already advanced by the releaser before the
            // block became free, so allocation only needs a plain load. The
            // release-side bump alone makes every previous handle stale.
            const generation = block.generation.load(.monotonic);
            if (!self.single_ref and !self.recoverable) block.refcount.store(1, .monotonic);
            if (header.flags & abi.Flags.no_stats == 0) {
                _ = header.free_count.fetchSub(1, .acq_rel);
            }
            return .{
                .handle = .{
                    .segment_id = header.segment_id,
                    .generation = @truncate(generation),
                    .offset = offset,
                    .length = 0,
                },
                .payload = self.payloadAt(offset, self.payloadCapacity()),
                .block = block,
            };
        }

        var spin: usize = 0;
        while (true) : (spin += 1) {
            const head = header.free_head.load(.acquire);
            const head_offset = head & abi.free_list_offset_mask;
            if (head_offset == 0) return error.Exhausted;

            const block = self.blockAtOffset(head_offset);
            const next = block.next_free.load(.monotonic) & abi.free_list_offset_mask;
            const new_head = ((head >> abi.free_list_offset_bits) +% 1) << abi.free_list_offset_bits | next;
            if (header.free_head.cmpxchgWeak(head, new_head, .acq_rel, .acquire) == null) {
                const generation = block.generation.load(.monotonic);
                block.payload_len.store(0, .monotonic);
                self.initializeLoan(block);

                if (header.flags & abi.Flags.no_stats == 0) {
                    _ = header.free_count.fetchSub(1, .acq_rel);
                }

                return .{
                    .handle = .{
                        .segment_id = header.segment_id,
                        .generation = @truncate(generation),
                        .offset = head_offset,
                        .length = 0,
                    },
                    .payload = self.payloadAt(head_offset, self.payloadCapacity()),
                    .block = block,
                };
            } else {
                // Lost the race; retry from the new head.
                if (spin > 1 << 20) return error.Exhausted;
                std.atomic.spinLoopHint();
            }
        }
    }

    /// Pop up to `out.len` blocks with one free-list CAS. Returns the number
    /// initialized; the caller may loop when it needs more.
    pub fn allocBatch(self: *Arena, out: []Allocation) usize {
        var operation_guard = operation.enter(self.segment) catch return 0;
        defer operation_guard.deinit();
        if (epoch.exhausted(self.header)) return 0;
        if (out.len == 0) return 0;
        const header = self.header;

        if (self.flat) {
            const max_batch = 64;
            return self.allocFlat(out[0..@min(out.len, max_batch)]);
        }

        if (header.block_count == 1) {
            out[0] = self.alloc() catch return 0;
            return 1;
        }

        const max_batch = 64;
        const limit = @min(out.len, max_batch);
        var offsets: [max_batch]u64 = undefined;

        var spin: usize = 0;
        while (true) : (spin += 1) {
            const head = header.free_head.load(.acquire);
            const head_offset = head & abi.free_list_offset_mask;
            if (head_offset == 0) return 0;

            var count: usize = 0;
            var current = head_offset;
            while (count < limit and current != 0) {
                offsets[count] = current;
                const block = self.blockAtOffset(current);
                current = block.next_free.load(.monotonic) & abi.free_list_offset_mask;
                count += 1;
            }

            const new_head = ((head >> abi.free_list_offset_bits) +% 1) << abi.free_list_offset_bits | current;
            if (header.free_head.cmpxchgWeak(head, new_head, .acq_rel, .acquire) == null) {
                var index: usize = 0;
                while (index < count) : (index += 1) {
                    const offset = offsets[index];
                    const block = self.blockAtOffset(offset);
                    const generation = block.generation.load(.monotonic);
                    self.initializeLoan(block);
                    out[index] = .{
                        .handle = .{
                            .segment_id = self.segment_id,
                            .generation = @truncate(generation),
                            .offset = offset,
                            .length = 0,
                        },
                        .payload = self.payloadAt(offset, self.payload_capacity),
                        .block = block,
                    };
                }
                if (header.flags & abi.Flags.no_stats == 0) {
                    _ = header.free_count.fetchSub(count, .acq_rel);
                }
                return count;
            }
            if (spin > 1 << 20) return 0;
            std.atomic.spinLoopHint();
        }
    }

    /// Pop up to `out.len` blocks directly into loan-like records. This fuses
    /// the free-list pop with the loan construction so the caller does not pay
    /// for an intermediate `Allocation` array. `out` elements must have
    /// `topic`, `handle`, `payload`, `state` and `block` fields.
    pub fn allocBatchLoans(self: *Arena, topic: anytype, state: anytype, out: anytype, length: u64) usize {
        var operation_guard = operation.enter(self.segment) catch return 0;
        defer operation_guard.deinit();
        if (epoch.exhausted(self.header)) return 0;
        if (out.len == 0) return 0;
        const max_batch = 64;
        const limit = @min(out.len, max_batch);

        if (self.flat and self.spsc) {
            const header = self.header;
            var head = header.free_head.load(.monotonic);
            const tail = header.free_tail.load(.acquire);
            var available = tail -% head;
            // Defensive recovery: a misbehaving pusher can overrun the ring.
            // Drop the oldest entries instead of reading overwritten slots.
            if (available > self.free_list_capacity) {
                head = tail -% self.free_list_capacity;
                header.free_head.store(head, .release);
                available = self.free_list_capacity;
            }
            if (available == 0) return 0;

            const count: usize = @intCast(@min(@as(u64, @intCast(limit)), available));
            var index: usize = 0;
            while (index < count) : (index += 1) {
                const entry = self.free_entries[(head + index) & self.free_list_mask];
                const generation: u32 = @truncate(entry >> 32);
                const block_index: u32 = @truncate(entry);
                const offset = self.data_offset + @as(u64, block_index) * self.block_size;
                out[index] = .{
                    .topic = topic,
                    .handle = .{
                        .segment_id = self.segment_id,
                        .generation = generation,
                        .offset = offset,
                        .length = @truncate(length),
                    },
                    .payload = self.payloadAt(offset, self.payload_capacity),
                    .state = state,
                    .block = self.blockAtOffset(offset),
                };
            }
            header.free_head.store(head + count, .release);
            if (header.flags & abi.Flags.no_stats == 0) {
                _ = header.free_count.fetchSub(count, .acq_rel);
            }
            return count;
        }

        // Non-flat (fan-out / transient-local) fused path: pop the intrusive
        // free list and build the loan records directly, without an
        // intermediate `Allocation` array. Flat topics use the compact free
        // entry array or the MPMC free-slot ring instead.
        if (!self.flat) {
            const header = self.header;
            if (header.block_count == 1) {
                const allocation = self.alloc() catch return 0;
                out[0] = .{
                    .topic = topic,
                    .handle = .{
                        .segment_id = self.segment_id,
                        .generation = allocation.handle.generation,
                        .offset = allocation.handle.offset,
                        .length = @truncate(length),
                    },
                    .payload = allocation.payload,
                    .state = state,
                    .block = allocation.block,
                };
                return 1;
            }

            var offsets: [max_batch]u64 = undefined;
            var spin: usize = 0;
            while (true) : (spin += 1) {
                const head = header.free_head.load(.acquire);
                const head_offset = head & abi.free_list_offset_mask;
                if (head_offset == 0) return 0;

                var count: usize = 0;
                var current = head_offset;
                while (count < limit and current != 0) {
                    offsets[count] = current;
                    const block = self.blockAtOffset(current);
                    current = block.next_free.load(.monotonic) & abi.free_list_offset_mask;
                    count += 1;
                }

                const new_head = ((head >> abi.free_list_offset_bits) +% 1) << abi.free_list_offset_bits | current;
                if (header.free_head.cmpxchgWeak(head, new_head, .acq_rel, .acquire) == null) {
                    var index: usize = 0;
                    while (index < count) : (index += 1) {
                        const offset = offsets[index];
                        const block = self.blockAtOffset(offset);
                        const generation = block.generation.load(.monotonic);
                        block.payload_len.store(0, .monotonic);
                        self.initializeLoan(block);
                        out[index] = .{
                            .topic = topic,
                            .handle = .{
                                .segment_id = self.segment_id,
                                .generation = @truncate(generation),
                                .offset = offset,
                                .length = @truncate(length),
                            },
                            .payload = self.payloadAt(offset, self.payload_capacity),
                            .state = state,
                            .block = block,
                        };
                    }
                    if (header.flags & abi.Flags.no_stats == 0) {
                        _ = header.free_count.fetchSub(count, .acq_rel);
                    }
                    return count;
                }
                if (spin > 1 << 20) return 0;
                std.atomic.spinLoopHint();
            }
        }

        var allocations: [max_batch]Allocation = undefined;
        const count = self.allocBatch(allocations[0..limit]);
        for (0..count) |index| {
            var handle = allocations[index].handle;
            handle.length = @truncate(length);
            out[index] = .{
                .topic = topic,
                .handle = handle,
                .payload = allocations[index].payload,
                .state = state,
                .block = allocations[index].block,
            };
        }
        return count;
    }

    /// Pop up to `out.len` free entries. The SPSC path uses plain head/tail
    /// positions; the MPMC path reserves a range with one head CAS and uses
    /// per-slot sequence numbers.
    fn allocFlat(self: *Arena, out: []Allocation) usize {
        if (out.len == 0) return 0;
        if (self.spsc) return self.allocFlatSpsc(out);
        return self.allocFlatMc(out);
    }

    fn allocFlatSpsc(self: *Arena, out: []Allocation) usize {
        const header = self.header;
        var head = header.free_head.load(.monotonic);
        const tail = header.free_tail.load(.acquire);
        var available = tail -% head;
        // Defensive recovery: a misbehaving pusher can overrun the ring.
        // Drop the oldest entries instead of reading overwritten slots.
        if (available > self.free_list_capacity) {
            head = tail -% self.free_list_capacity;
            header.free_head.store(head, .release);
            available = self.free_list_capacity;
        }
        if (available == 0) return 0;

        const count: usize = @intCast(@min(@as(u64, @intCast(out.len)), available));
        var index: usize = 0;
        while (index < count) : (index += 1) {
            const entry = self.free_entries[(head + index) & self.free_list_mask];
            out[index] = self.allocationFromEntry(entry);
        }
        header.free_head.store(head + count, .release);
        if (header.flags & abi.Flags.no_stats == 0) {
            _ = header.free_count.fetchSub(count, .acq_rel);
        }
        return count;
    }

    fn allocFlatMc(self: *Arena, out: []Allocation) usize {
        const header = self.header;
        const mask = self.free_list_mask;
        var pos = header.free_head.load(.monotonic);
        var spin: usize = 0;
        while (true) {
            var n: usize = 0;
            while (n < out.len) {
                const sequence = pos + @as(u64, @intCast(n));
                const slot = &self.free_slots[sequence & mask];
                if (slot.seq.load(.acquire) != sequence + 1) break;
                n += 1;
            }
            if (n == 0) return 0;

            const new_pos = pos + @as(u64, @intCast(n));
            if (header.free_head.cmpxchgWeak(pos, new_pos, .acquire, .monotonic) == null) {
                var index: usize = 0;
                while (index < n) : (index += 1) {
                    const sequence = pos + @as(u64, @intCast(index));
                    const slot = &self.free_slots[sequence & mask];
                    out[index] = self.allocationFromEntry(slot.entry);
                    slot.seq.store(sequence + self.free_list_capacity, .release);
                }
                if (header.flags & abi.Flags.no_stats == 0) {
                    _ = header.free_count.fetchSub(n, .acq_rel);
                }
                return n;
            }
            spin += 1;
            if (spin & 0x3ff == 0) {
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
            pos = header.free_head.load(.monotonic);
        }
    }

    fn allocationFromEntry(self: *Arena, entry: u64) Allocation {
        const generation: u32 = @truncate(entry >> 32);
        const block_index: u32 = @truncate(entry);
        const offset = self.data_offset + @as(u64, block_index) * self.block_size;
        const block = self.blockAtOffset(offset);
        if (self.check_state) {
            if (!self.single_ref) block.refcount.store(1, .monotonic);
            block.state.store(@intFromEnum(abi.BlockState.loaned), .release);
        }
        return .{
            .handle = .{
                .segment_id = self.segment_id,
                .generation = generation,
                .offset = offset,
                .length = 0,
            },
            .payload = self.payloadAt(offset, self.payload_capacity),
            .block = block,
        };
    }

    /// Release a flat-topic block and return its packed free-list entry.
    /// Flat topics always hold a single reference, so no refcount update is
    /// needed. The caller batches the entries and calls `pushFreeEntries`.
    /// The SPSC generation lives in the contiguous per-block array, so this
    /// path does not touch the (potentially far-strided) block header.
    pub fn releaseFlatBlockEntry(self: *Arena, block: *abi.BlockHeader) ?u64 {
        std.debug.assert(self.flat and self.single_ref);
        return self.prepareFlatBlockEntry(block);
    }

    fn prepareFlatBlockEntry(self: *Arena, block: *abi.BlockHeader) ?u64 {
        if (!self.spsc) {
            // MPMC small blocks keep the per-block header generation: a packed
            // array would false-share between consumer cores.
            const generation = epoch.advanceBlock(self.header, block, block.generation.load(.monotonic)) orelse return null;
            block.generation.store(generation, .release);
            block.state.store(@intFromEnum(abi.BlockState.free), .release);
            const index: u32 = @truncate(block.next_free.load(.monotonic));
            return (@as(u64, @truncate(generation)) << 32) | index;
        }
        const index = self.blockIndexFromPtr(block);
        std.debug.assert(index < self.block_count);
        const generation = epoch.advanceBlock(self.header, block, self.generations[index]) orelse return null;
        self.generations[index] = generation;
        return (@as(u64, generation) << 32) | @as(u32, @intCast(index));
    }

    /// Push freed entries. SPSC pushes are serialized with `free_lock` because
    /// the producer may also push on cancel/eviction; MPMC pushes reserve a
    /// range with one tail CAS and per-slot sequence numbers.
    pub fn pushFreeEntries(self: *Arena, entries: []const u64) void {
        if (entries.len == 0) return;
        if (self.spsc) return self.pushFreeEntriesSpsc(entries);
        return self.pushFreeEntriesMc(entries);
    }

    fn pushFreeEntriesSpsc(self: *Arena, entries: []const u64) void {
        const header = self.header;
        var spin: usize = 0;
        while (header.free_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            if (spin > 1 << 20) return;
            spin += 1;
            std.atomic.spinLoopHint();
        }
        defer header.free_lock.store(0, .release);

        const tail = header.free_tail.load(.monotonic);
        // The consumer is the only hot-path pusher. The producer validates the
        // free-list occupancy when it pops, so this path does not load the
        // producer-owned `free_head` line.
        var index: usize = 0;
        while (index < entries.len) : (index += 1) {
            self.free_entries[(tail + index) & self.free_list_mask] = entries[index];
        }
        header.free_tail.store(tail + entries.len, .release);
        if (header.flags & abi.Flags.no_stats == 0) {
            _ = header.free_count.fetchAdd(entries.len, .acq_rel);
        }
    }

    fn pushFreeEntriesMc(self: *Arena, entries: []const u64) void {
        const header = self.header;
        const mask = self.free_list_mask;
        var pushed: usize = 0;
        var spin: usize = 0;
        while (pushed < entries.len) {
            const pos = header.free_tail.load(.monotonic);
            var n: usize = 0;
            while (pushed + n < entries.len) {
                const sequence = pos + @as(u64, @intCast(n));
                const slot = &self.free_slots[sequence & mask];
                if (slot.seq.load(.acquire) != sequence) break;
                n += 1;
            }
            if (n == 0) {
                spin += 1;
                if (spin & 0x3ff == 0) {
                    std.Thread.yield() catch {};
                } else {
                    std.atomic.spinLoopHint();
                }
                continue;
            }
            spin = 0;
            const new_pos = pos + @as(u64, @intCast(n));
            if (header.free_tail.cmpxchgWeak(pos, new_pos, .acq_rel, .monotonic) == null) {
                var index: usize = 0;
                while (index < n) : (index += 1) {
                    const sequence = pos + @as(u64, @intCast(index));
                    const slot = &self.free_slots[sequence & mask];
                    slot.entry = entries[pushed + index];
                    slot.seq.store(sequence + 1, .release);
                }
                pushed += n;
                if (header.flags & abi.Flags.no_stats == 0) {
                    _ = header.free_count.fetchAdd(n, .acq_rel);
                }
            }
        }
    }

    /// Allocate the single direct-handoff block without claiming it in shared
    /// memory. Direct topics are SPSC and the block state is the queue: leaving
    /// it `free` until `publishDirect` removes one shared-memory store from the
    /// handoff chain, and `take` cannot observe the block until it is
    /// published.
    pub fn allocDirect(self: *Arena) Error!Allocation {
        if (epoch.exhausted(self.header)) return error.GenerationExhausted;
        if (self.direct_loan_generation != null) return error.Exhausted;
        const header = self.header;
        std.debug.assert(header.block_count == 1);
        const offset = header.data_offset;
        const block = self.blockAtOffset(offset);
        if (self.recover_direct) {
            // A free block is claimed with one ownership transfer: the
            // direct CAS fetches the line exclusively instead of loading it
            // shared and then upgrading. After a failed CAS the consumer
            // still owns the block, so poll read-only until it releases;
            // repeated failed CASes would otherwise keep stealing the line
            // from the consumer's release.
            if (header.recovery_gate.load(.acquire) != 0) {
                self.direct_retries +%= 1;
                if (self.direct_retries & 0xff == 0) try self.maybeRecoverDirect();
                return error.Exhausted;
            }
            if (self.direct_actor == null) self.direct_actor = direct_runtime.producer(self.segment) catch |err| return if (err == error.GenerationExhausted) error.GenerationExhausted else error.InvalidState;
            const actor = self.direct_actor.?;
            const row = &self.segment.processSlots()[actor.index];
            if (row.generation.load(.acquire) != actor.generation or row.identity.load(.acquire) != self.segment.process_identity) {
                self.direct_actor = direct_runtime.producer(self.segment) catch |err| return if (err == error.GenerationExhausted) error.GenerationExhausted else error.InvalidState;
            }
            const owned = direct_owner.encode(.loaned, self.direct_actor.?) catch unreachable;
            if (self.direct_poll) {
                if (direct_runtime.word(block).load(.acquire) != 0) {
                    self.direct_retries +%= 1;
                    if (self.direct_retries & 0xff == 0) try self.maybeRecoverDirect();
                    return error.Exhausted;
                }
            }
            if (direct_runtime.word(block).cmpxchgStrong(0, owned, .acq_rel, .acquire) != null) {
                self.direct_poll = true;
                self.direct_retries +%= 1;
                if (self.direct_retries & 0xff != 0) return error.Exhausted;
                try self.maybeRecoverDirect();
                if (direct_runtime.word(block).cmpxchgStrong(0, owned, .acq_rel, .acquire) != null) return error.Exhausted;
            }
            self.direct_poll = false;
            const claimed_actor = self.direct_actor.?;
            const claimed_row = &self.segment.processSlots()[claimed_actor.index];
            if (header.recovery_gate.load(.acquire) != 0 or
                claimed_row.generation.load(.acquire) != claimed_actor.generation or
                claimed_row.identity.load(.acquire) != self.segment.process_identity)
            {
                _ = direct_runtime.word(block).cmpxchgStrong(owned, 0, .acq_rel, .acquire);
                return error.Exhausted;
            }
        } else if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.free)) return error.Exhausted;

        var generation = block.generation.load(.monotonic);
        if (self.recover_direct) {
            // The successful loan CAS already excludes every other actor.
            // Publish releases this generation with the rest of the header.
            generation = epoch.advanceBlock(header, block, generation) orelse {
                const owned = direct_owner.encode(.loaned, self.direct_actor.?) catch unreachable;
                _ = direct_runtime.resetBlock(self.segment, block, owned);
                return error.GenerationExhausted;
            };
            block.generation.store(generation, .monotonic);
        }
        self.direct_loan_generation = @truncate(generation);
        if (header.flags & abi.Flags.no_stats == 0) {
            if (self.recover_direct) header.free_count.store(0, .release) else _ = header.free_count.fetchSub(1, .acq_rel);
        }
        // The previous consumer read the payload, so the line is in its
        // cache. Start the ownership fetch for this producer's writes while
        // the loan bookkeeping above drains.
        @prefetch(self.payloadAt(offset, self.payloadCapacity()).ptr, .{ .rw = .write, .locality = 3, .cache = .data });
        return .{
            .handle = .{
                .segment_id = header.segment_id,
                .generation = @truncate(generation),
                .offset = offset,
                .length = 0,
            },
            .payload = self.payloadAt(offset, self.payloadCapacity()),
            .block = block,
        };
    }

    fn maybeRecoverDirect(self: *Arena) Error!void {
        // A busy live reader is ordinary backpressure. PID probing belongs
        // to occasional slow-path sweeps, not every short spin interval.
        const now = platform.coarseMonotonicNanos();
        if (self.last_direct_reap_ns != 0 and now - self.last_direct_reap_ns < 100 * std.time.ns_per_ms) return;
        self.last_direct_reap_ns = now;
        _ = direct_runtime.recover(self.segment) catch return error.InvalidState;
    }

    /// Publish the direct-handoff block. The release store on `state` is the
    /// handoff signal; the payload length is visible before it.
    pub fn publishDirect(self: *Arena, block: *abi.BlockHeader, handle: abi.MessageHandle) Error!void {
        if (block != self.directBlock() or !self.ownsDirect(handle)) return error.InvalidState;
        block.payload_len.store(@truncate(handle.length), .release);
        if (self.recover_direct) {
            const published = direct_owner.encode(.published, direct_runtime.queueActor(self.segment)) catch unreachable;
            // ownsDirect validated this producer's exclusive loan. Recovery
            // and forced reset preserve a live producer, so publication needs
            // only the release store that hands this cache line to the reader.
            direct_runtime.word(block).store(published, .release);
        } else block.state.store(@intFromEnum(abi.BlockState.published), .release);
        self.direct_loan_generation = null;
        const header = self.header;
        if (header.flags & abi.Flags.no_stats == 0) {
            const count = header.published_count.load(.monotonic);
            header.published_count.store(count +% 1, .release);
        }
    }

    /// Discard a direct loan that was never published. The generation bump
    /// invalidates the handle issued by `allocDirect`.
    pub fn cancelDirect(self: *Arena, block: *abi.BlockHeader, handle: abi.MessageHandle) Error!void {
        if (block != self.directBlock() or !self.ownsDirect(handle)) return error.InvalidState;
        if (self.recover_direct) {
            const expected = direct_owner.encode(.loaned, self.direct_actor.?) catch unreachable;
            if (!direct_runtime.resetBlock(self.segment, block, expected)) return error.InvalidState;
        } else {
            const generation = block.generation.load(.monotonic);
            if (epoch.advanceBlock(self.header, block, generation)) |next| {
                block.generation.store(next, .release);
                block.state.store(@intFromEnum(abi.BlockState.free), .release);
                if (self.header.flags & abi.Flags.no_stats == 0) _ = self.header.free_count.fetchAdd(1, .acq_rel);
            }
        }
        self.direct_loan_generation = null;
    }

    fn ownsDirect(self: *const Arena, handle: abi.MessageHandle) bool {
        const generation = self.direct_loan_generation orelse return false;
        if (self.recover_direct) {
            const actor = self.direct_actor orelse return false;
            if (direct_runtime.word(self.directBlock()).load(.acquire) != (direct_owner.encode(.loaned, actor) catch unreachable)) return false;
        }
        return handle.segment_id == self.segment_id and
            handle.offset == self.data_offset and handle.generation == generation and
            @as(u32, @truncate(self.directBlock().generation.load(.monotonic))) == generation;
    }

    /// Block header used by direct single-block topics.
    pub fn directBlock(self: *const Arena) *abi.BlockHeader {
        return self.blockAtOffset(self.data_offset);
    }

    /// Whether a direct topic has a sample waiting to be taken.
    pub fn directQueued(self: *const Arena) bool {
        return self.loadState(self.directBlock()) == @intFromEnum(abi.BlockState.published);
    }

    pub fn payloadAt(self: *Arena, offset: u64, length: u64) []u8 {
        const base = self.segment.memory.ptr + offset + self.payload_offset;
        return base[0..@intCast(length)];
    }

    pub fn payloadAtConst(self: *const Arena, offset: u64, length: u64) []const u8 {
        const base: [*]const u8 = self.segment.memory.ptr + offset + self.payload_offset;
        return base[0..@intCast(length)];
    }

    /// Application user header for a block. Empty when the topic has no user
    /// header configured.
    pub fn userHeaderAt(self: *Arena, offset: u64) []u8 {
        const base = self.segment.memory.ptr + offset + abi.block_header_bytes;
        return base[0..@intCast(self.user_header_bytes)];
    }

    pub fn userHeaderAtConst(self: *const Arena, offset: u64) []const u8 {
        const base: [*]const u8 = self.segment.memory.ptr + offset + abi.block_header_bytes;
        return base[0..@intCast(self.user_header_bytes)];
    }

    /// Validate a handle and return its block header. Never trusts offsets.
    pub fn validate(self: *const Arena, handle: abi.MessageHandle) Error!*abi.BlockHeader {
        if (handle.segment_id != self.segment_id) return error.ForeignSegment;
        if (handle.length > self.payload_capacity) return error.PayloadTooLarge;
        if (handle.offset < self.data_offset) return error.InvalidOffset;

        const relative = handle.offset - self.data_offset;
        if (relative >= self.block_bytes) return error.InvalidOffset;
        if (self.block_is_pow2) {
            if (relative & (self.block_size - 1) != 0) return error.MisalignedOffset;
        } else {
            if (relative % self.block_size != 0) return error.MisalignedOffset;
        }

        const block = self.blockAtOffset(handle.offset);
        const check_retired = handle.generation == std.math.maxInt(u32) or
            (self.trusted_local and epoch.exhausted(self.header));
        if (check_retired and block.generation.load(.acquire) == epoch.retired_block) return error.StaleHandle;
        if (self.flat and self.spsc) {
            // Same-process trusted topics skip the generation check: the ring
            // slot is the publication signal and a forged handle cannot cross
            // the process boundary. Once the segment is shared, the check comes
            // back even for trusted topics.
            if (!self.trusted_local or (self.header.flags & abi.Flags.shared != 0)) {
                if (self.generations[self.blockIndex(relative)] != handle.generation) {
                    return error.StaleHandle;
                }
            }
        } else {
            const generation = block.generation.load(.acquire);
            if (@as(u32, @truncate(generation)) != handle.generation) return error.StaleHandle;
        }

        if (self.recover_direct and self.loadState(block) == @intFromEnum(abi.BlockState.free)) return error.StaleHandle;
        if (self.check_state) {
            const state = self.loadState(block);
            if (state == @intFromEnum(abi.BlockState.free)) return error.FreedHandle;
        }
        return block;
    }

    /// Mark a block that the caller already validated as published.
    pub fn markPublishedBlock(self: *Arena, block: *abi.BlockHeader, handle: abi.MessageHandle) Error!void {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        if (self.flat) {
            self.countPublished();
            return;
        }
        const state = self.loadState(block);
        if (state != @intFromEnum(abi.BlockState.loaned)) return error.InvalidState;
        self.markPublishedAssumeLoaned(block, handle);
    }

    /// Mark a block published when the caller owns the loan and already
    /// checked that it is in the `loaned` state.
    pub fn markPublishedAssumeLoaned(self: *Arena, block: *abi.BlockHeader, handle: abi.MessageHandle) void {
        var operation_guard = operation.enter(self.segment) catch unreachable;
        defer operation_guard.deinit();
        if (self.flat) {
            // The ring slot is the publication signal; the block header stays
            // owned by the consumer.
            self.countPublished();
            return;
        }
        block.payload_len.store(@truncate(handle.length), .release);
        if (self.recoverable) references(block).publish() catch unreachable else block.state.store(@intFromEnum(abi.BlockState.published), .release);
        self.countPublished();
    }

    pub fn markPublishedWithQueues(self: *Arena, block: *abi.BlockHeader, handle: abi.MessageHandle, owners: u16) void {
        var operation_guard = operation.enter(self.segment) catch unreachable;
        defer operation_guard.deinit();
        std.debug.assert(self.recoverable);
        block.payload_len.store(@truncate(handle.length), .release);
        references(block).publishWithQueues(owners);
        self.countPublished();
    }

    fn countPublished(self: *Arena) void {
        const header = self.header;
        if (header.flags & abi.Flags.no_stats != 0) return;
        if (header.flags & abi.Flags.spsc != 0) {
            const count = header.published_count.load(.monotonic);
            header.published_count.store(count +% 1, .release);
        } else {
            _ = header.published_count.fetchAdd(1, .acq_rel);
        }
    }

    /// Mark the block published and account it. The queue takes ownership of
    /// the single reference held by the loan.
    pub fn markPublished(self: *Arena, handle: abi.MessageHandle) Error!void {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        const block = try self.validate(handle);
        return self.markPublishedBlock(block, handle);
    }

    /// Add `count` references to a published block with one atomic RMW. Used by
    /// fan-out delivery to reserve references for several subscribers at once.
    pub fn retainMany(self: *Arena, handle: abi.MessageHandle, count: u32) Error!void {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        if (count == 0) return;
        if (self.single_ref) return error.InvalidState;
        const block = try self.validate(handle);
        if (self.loadState(block) != @intFromEnum(abi.BlockState.published)) return error.InvalidState;
        if (self.recoverable) references(block).retainProducer(count) catch return error.InvalidState else _ = block.refcount.fetchAdd(count, .acq_rel);
    }

    /// Add one reference to a published block (transient-local latch).
    pub fn retain(self: *Arena, handle: abi.MessageHandle) Error!void {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        if (self.single_ref) return error.InvalidState;
        const block = try self.validate(handle);
        if (self.loadState(block) != @intFromEnum(abi.BlockState.published)) return error.InvalidState;
        if (self.recoverable) references(block).retainProducer(1) catch return error.InvalidState else _ = block.refcount.fetchAdd(1, .acq_rel);
    }

    /// Return a published block to the loaned state when the queue rejected it
    /// (QoS `block` policy). The caller still owns the loan and may retry.
    pub fn revertPublished(self: *Arena, handle: abi.MessageHandle) Error!void {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        if (self.flat) {
            // Nothing was written to the block header at publish, so the loan
            // simply stays retryable.
            return;
        }
        const block = try self.validate(handle);
        if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.published)) return error.InvalidState;
        block.state.store(@intFromEnum(abi.BlockState.loaned), .release);
        if (self.header.flags & abi.Flags.no_stats == 0) {
            _ = self.header.published_count.fetchSub(1, .acq_rel);
        }
    }

    /// Release one reference. The last reference returns the block to the free
    /// list and bumps the generation, invalidating every outstanding handle.
    /// Both loaned (cancel) and published (take/drop) blocks use this path.
    pub fn release(self: *Arena, handle: abi.MessageHandle) Error!void {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        const block = try self.validate(handle);
        return self.releaseBlock(block, handle);
    }

    /// Release a block that the caller already validated.
    pub fn releaseBlock(self: *Arena, block: *abi.BlockHeader, handle: abi.MessageHandle) Error!void {
        if (self.recover_direct) return error.InvalidState;
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        if (self.recoverable) {
            if (!(references(block).releaseProducer() catch return error.RefcountUnderflow)) return;
            return self.recycleBlock(block, handle);
        }
        if (!self.single_ref) {
            const old = block.refcount.fetchSub(1, .acq_rel);
            if (old == 0) {
                // Underflow guard: restore a sane value and reject.
                block.refcount.store(0, .monotonic);
                return error.RefcountUnderflow;
            }
            if (old != 1) return;
        }

        if (self.flat) {
            if (!self.single_ref) block.refcount.store(0, .monotonic);
            if (self.prepareFlatBlockEntry(block)) |entry| self.pushFreeEntries(&.{entry});
            return;
        }

        return self.recycleBlock(block, handle);
    }

    pub fn recycleBlock(self: *Arena, block: *abi.BlockHeader, handle: abi.MessageHandle) Error!void {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        // Last owner: invalidate handles, then publish the block to the free
        // list. The generation bump happens before the state store so a
        // concurrent allocator observes a new generation with the block.
        // Exactly one thread owns this transition, so a plain load/store
        // replaces an atomic RMW.
        const generation = epoch.advanceBlock(self.header, block, block.generation.load(.monotonic)) orelse return;
        block.generation.store(generation, .release);
        self.markFree(block);

        const header = self.header;
        if (header.block_count == 1) {
            if (header.flags & abi.Flags.no_stats == 0) {
                _ = header.free_count.fetchAdd(1, .acq_rel);
            }
            return;
        }
        var spin: usize = 0;
        while (true) : (spin += 1) {
            const head = header.free_head.load(.acquire);
            const head_offset = head & abi.free_list_offset_mask;
            block.next_free.store(head_offset, .monotonic);
            const new_head = ((head >> abi.free_list_offset_bits) +% 1) << abi.free_list_offset_bits | handle.offset;
            if (header.free_head.cmpxchgWeak(head, new_head, .acq_rel, .acquire) == null) {
                if (header.flags & abi.Flags.no_stats == 0) {
                    _ = header.free_count.fetchAdd(1, .acq_rel);
                }
                return;
            }
            if (spin > 1 << 20) return error.InvalidState;
            std.atomic.spinLoopHint();
        }
    }

    /// Release several references and push all newly freed blocks with one
    /// free-list CAS. Invalid or still-retained handles are skipped.
    pub fn releaseBatch(self: *Arena, handles: []const abi.MessageHandle) usize {
        var operation_guard = operation.enter(self.segment) catch return 0;
        defer operation_guard.deinit();
        if (handles.len == 0) return 0;
        var blocks: [64]*abi.BlockHeader = undefined;
        var kept: [64]abi.MessageHandle = undefined;
        const limit = @min(handles.len, blocks.len);
        var count: usize = 0;
        for (handles[0..limit]) |handle| {
            const block = self.validate(handle) catch continue;
            blocks[count] = block;
            kept[count] = handle;
            count += 1;
        }
        var released = self.releaseBlocks(blocks[0..count], kept[0..count]);
        for (handles[limit..]) |handle| {
            self.release(handle) catch continue;
            released += 1;
        }
        return released;
    }

    /// Release blocks that the caller already validated.
    pub fn releaseBlocks(self: *Arena, blocks: []const *abi.BlockHeader, handles: []const abi.MessageHandle) usize {
        var operation_guard = operation.enter(self.segment) catch return 0;
        defer operation_guard.deinit();
        const limit = @min(blocks.len, handles.len);
        if (limit == 0) return 0;
        const header = self.header;

        if (self.flat) {
            var entries: [64]u64 = undefined;
            var count: usize = 0;
            var retired: usize = 0;
            for (blocks[0..limit], handles[0..limit]) |block, _| {
                if (!self.single_ref) {
                    const old = block.refcount.fetchSub(1, .acq_rel);
                    if (old == 0) {
                        block.refcount.store(0, .monotonic);
                        continue;
                    }
                    if (old != 1) continue;
                }
                if (self.prepareFlatBlockEntry(block)) |entry| {
                    entries[count] = entry;
                    count += 1;
                } else {
                    retired += 1;
                }
            }
            if (count > 0) self.pushFreeEntries(entries[0..count]);
            return count + retired;
        }

        if (header.block_count == 1) {
            var released: usize = 0;
            for (blocks[0..limit], handles[0..limit]) |block, handle| {
                self.releaseBlock(block, handle) catch continue;
                released += 1;
            }
            return released;
        }

        var chain_head: u64 = 0;
        var chain_tail: u64 = 0;
        var released: usize = 0;
        var retired: usize = 0;

        for (blocks[0..limit], handles[0..limit]) |block, handle| {
            if (self.recoverable) {
                if (!(references(block).releaseProducer() catch continue)) continue;
            } else if (!self.single_ref) {
                const old = block.refcount.fetchSub(1, .acq_rel);
                if (old == 0) {
                    block.refcount.store(0, .monotonic);
                    continue;
                }
                if (old != 1) continue;
            }

            const generation = epoch.advanceBlock(header, block, block.generation.load(.monotonic)) orelse {
                retired += 1;
                continue;
            };
            block.generation.store(generation, .release);
            self.markFree(block);
            block.payload_len.store(0, .monotonic);

            if (chain_head == 0) {
                chain_head = handle.offset;
            } else {
                self.blockAtOffset(chain_tail).next_free.store(handle.offset, .monotonic);
            }
            chain_tail = handle.offset;
            released += 1;
        }

        if (chain_head == 0) return retired;

        var spin: usize = 0;
        while (true) : (spin += 1) {
            const head = header.free_head.load(.acquire);
            const head_offset = head & abi.free_list_offset_mask;
            self.blockAtOffset(chain_tail).next_free.store(head_offset, .monotonic);
            const new_head = ((head >> abi.free_list_offset_bits) +% 1) << abi.free_list_offset_bits | chain_head;
            if (header.free_head.cmpxchgWeak(head, new_head, .acq_rel, .acquire) == null) {
                if (header.flags & abi.Flags.no_stats == 0) {
                    _ = header.free_count.fetchAdd(released, .acq_rel);
                }
                return released + retired;
            }
            if (spin > 1 << 20) return 0;
            std.atomic.spinLoopHint();
        }
    }

    /// Discard a loan that was never published.
    pub fn cancel(self: *Arena, handle: abi.MessageHandle) Error!void {
        var operation_guard = try operation.enter(self.segment);
        defer operation_guard.deinit();
        const block = try self.validate(handle);
        if (self.check_state) {
            if (self.loadState(block) != @intFromEnum(abi.BlockState.loaned)) return error.InvalidState;
        }
        return self.releaseBlock(block, handle);
    }

    fn blockAtOffset(self: *const Arena, offset: u64) *abi.BlockHeader {
        return self.segment.blockAt(offset);
    }
};

test "arena: single-block fast path reuses the same block" {
    var segment = try Segment.create(.{
        .name = "arena-single",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 2,
    });
    defer segment.deinit();
    var arena = Arena.init(&segment);

    const first = try arena.alloc();
    try std.testing.expectError(error.Exhausted, arena.alloc());
    try arena.release(first.handle);

    const second = try arena.alloc();
    try std.testing.expectEqual(first.handle.offset, second.handle.offset);
    try std.testing.expect(second.handle.generation != first.handle.generation);
    try arena.release(second.handle);
}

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

test "arena: non-power-of-two block indexing is exact" {
    var segment = try Segment.create(.{
        .name = "arena-reciprocal",
        .block_size = 4160,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
    });
    defer segment.deinit();
    var arena = Arena.init(&segment);
    try std.testing.expect(!arena.block_is_pow2);

    var index: u64 = 0;
    while (index < 8) : (index += 1) {
        const relative = index * 4160;
        try std.testing.expectEqual(index, arena.blockIndex(relative));
    }

    const allocation = try arena.alloc();
    const relative = allocation.handle.offset - arena.data_offset;
    try std.testing.expectEqual(@as(u64, 0), relative % 4160);
    const allocated_index = arena.blockIndex(relative);
    try std.testing.expect(allocated_index < 8);
    try std.testing.expectEqual(allocated_index, arena.blockIndexFromPtr(allocation.block));
    try arena.release(allocation.handle);
}

test "arena: retainMany reserves multiple references with one RMW" {
    var segment = try Segment.create(.{
        .name = "arena-retain-many",
        .block_size = 256,
        .block_count = 4,
        .ring_capacity = 4,
        .track_stats = true,
    });
    defer segment.deinit();
    var arena = Arena.init(&segment);
    arena.single_ref = false;

    const allocation = try arena.alloc();
    try arena.markPublished(allocation.handle);
    try arena.retainMany(allocation.handle, 3);
    var index: usize = 0;
    while (index < 4) : (index += 1) {
        try arena.release(allocation.handle);
    }
    try std.testing.expectEqual(@as(u64, 4), segment.header.free_count.load(.acquire));
}
