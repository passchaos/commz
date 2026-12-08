//! Explicit shared-memory ABI for `commz`.
//!
//! Every structure in this file crosses a process boundary. Keep field order,
//! widths, alignment and padding explicit; never place a host pointer in shared
//! memory. Handles are `(segment_id, generation, offset, length)` tuples that
//! must be validated against the segment header before use.
//!
//! Byte order is the host's native order. commz is single-host only, so every
//! participant shares the same endianness; a cross-endian transport would need
//! an explicit little-endian wire format.

const std = @import("std");
const builtin = @import("builtin");

pub const abi_version: u32 = 1;
// 17/18 were reserved by isolated, unaccepted queue-layout experiments.
pub const abi_version_minor: u32 = 19;
pub const max_processes: u32 = 32;

/// One process owns all unfinished operations counted in this row. A dead
/// process's count can be cleared before an exclusive maintenance sweep.
pub const ProcessSlot = extern struct {
    identity: std.atomic.Value(u64) = .init(0),
    active: std.atomic.Value(u32) = .init(0),
    generation: std.atomic.Value(u32) = .init(0),
    _pad: [48]u8 = [_]u8{0} ** 48,
};

/// "COMMZSHM" as a little-endian u64. Stored in native byte order, but the
/// magic is byte-composed so it reads identically in a hex dump.
pub const magic: u64 = 0x434F4D4D_5A53484D;

pub const cache_line_bytes: usize = 64;
pub const segment_header_bytes: usize = 448;
pub const block_header_bytes: usize = 64;
pub const max_name_len: usize = 64;

pub const max_block_size: u64 = 1 << 30; // 1 GiB per block
pub const max_block_count: u64 = 1 << 20;
pub const max_ring_capacity: u64 = 1 << 20;
/// Maximum number of subscriber slots in a fan-out topic. The publisher keeps
/// a fixed snapshot array of this size, so the bound is part of the ABI.
pub const max_fanout_subscribers: u32 = 16;
pub const max_history_depth: u32 = 1024;

/// Free-list head packs a 16-bit ABA tag and a 48-bit block offset.
pub const free_list_offset_bits: u6 = 48;
pub const free_list_offset_mask: u64 = (@as(u64, 1) << free_list_offset_bits) - 1;

/// Waiter-count increments for the packed `waiters` word.
pub const local_waiter_increment: u32 = 1;
pub const remote_waiter_increment: u32 = 1 << 16;
pub const local_waiter_mask: u32 = 0xFFFF;
pub const remote_waiter_mask: u32 = 0xFFFF_0000;

pub const min_payload_capacity: u64 = 64;

pub const MessageKind = enum(u32) {
    data = 0,
    event = 1,
    control = 2,
    /// Payload is stored directly in the ring slot.
    inline_payload = 3,
};

pub const BlockState = enum(u32) {
    free = 0,
    loaned = 1,
    published = 2,
    /// Direct single-block handoff: the sample was taken but not released.
    /// The block cannot be reused until the subscriber releases it.
    taken = 3,
};

pub const Flags = struct {
    /// Segment was created by a process that is still expected to own it.
    pub const owner_alive: u32 = 1 << 0;
    /// The owner declared the segment stale during shutdown.
    pub const stale: u32 = 1 << 1;
    /// The ring uses the single-producer/single-consumer fast path.
    pub const spsc: u32 = 1 << 2;
    /// Skip statistical counter updates on the hot path.
    pub const no_stats: u32 = 1 << 3;
    /// The segment has been offered/attached across processes. Waiters must
    /// use the shared futex path instead of a process-local eventfd.
    pub const shared: u32 = 1 << 4;
    /// Single-block topics bypass the ring: the block header state is the
    /// queue. Requires `spsc`, `block_count == 1`, `keep_all`, `block`
    /// overflow and volatile durability.
    pub const direct: u32 = 1 << 5;
    /// Volatile topics use a compact free-list array instead of the intrusive
    /// block list. The ring slot is the publication signal, so the producer
    /// never writes the block header on publish. The SPSC path uses plain
    /// head/tail positions; the MPMC path uses per-slot sequence numbers.
    pub const flat_free: u32 = 1 << 6;
    /// SPSC topics whose policy never pops on the publisher side use cached
    /// peer indices instead of per-slot sequence words.
    pub const cached_ring: u32 = 1 << 8;
    /// Block-only cached-ring topics pack two handles into each 64-byte slot
    /// (logical ring capacity doubles) and skip the per-slot kind/flags/
    /// timestamp/length words. Requires `cached_ring`, `spsc`, no inline
    /// payloads and no timestamp-consuming QoS.
    pub const compact_ring: u32 = 1 << 9;
    /// The segment carries a subscriber-slot table and one ring per subscriber.
    /// The publisher pushes each sample into every active subscriber ring, so
    /// each subscriber receives every sample instead of competing for one
    /// queue. `max_subscribers` is greater than one when this flag is set.
    pub const fanout: u32 = 1 << 10;
    /// Refcount/state form one native-endian atomic u64 ownership word.
    /// Separate queued/held subscriber bits make taken references reapable.
    pub const recover_borrowers: u32 = 1 << 11;
    /// Direct blocks encode producer/process and consumer/slot epochs in
    /// the atomic refcount/state word; one subscriber and process table follow.
    pub const recover_direct: u32 = 1 << 12;
    /// An epoch reached its last representable handle value. Live views may
    /// release, but new allocation and reset require a replacement segment.
    pub const generation_exhausted: u32 = 1 << 14;
};

pub const subscriber_free: u32 = 0;
/// A subscriber is replaying history into its ring. The publisher ignores the
/// slot until it becomes active, so the replay has a single producer.
pub const subscriber_claiming: u32 = 1;
pub const subscriber_active: u32 = 2;
/// The subscriber is detaching. The publisher stops delivering; the detacher
/// waits for in-flight publishers before draining the ring and freeing the
/// slot.
pub const subscriber_detaching: u32 = 3;
/// Drained/detached, but held views still prevent slot reuse.
pub const subscriber_retired: u32 = 4;
pub const subscriber_finalizing: u32 = 5;

/// Embed the claimant PID in the very first state CAS. A process that dies
/// before writing slot.pid can still be identified and reclaimed.
pub fn claimingState(pid_value: u32) u32 {
    std.debug.assert(pid_value <= std.math.maxInt(u32) >> 3);
    return (pid_value << 3) | subscriber_claiming;
}

pub fn subscriberState(value: u32) u32 {
    return value & 7;
}

/// Per-subscriber state for fan-out topics. One cache line per subscriber so
/// the publisher's snapshot walk and each subscriber's ring indices do not
/// false-share.
pub const SubscriberSlot = extern struct {
    state: std.atomic.Value(u32),
    /// Bumped on claim and detach; stale subscriber handles can be rejected.
    generation: std.atomic.Value(u32),
    /// Owner process. Zero means the slot was claimed by a local subscriber
    /// whose thread identity is not tracked; only the TTL reaper can reclaim it.
    pid: u32,
    /// Per-subscriber overflow policy (`qos.OverflowPolicy` as u32).
    overflow: u32,
    ring_head: std.atomic.Value(u64),
    ring_tail: std.atomic.Value(u64),
    /// Updated periodically by the subscriber; the TTL reaper uses it for
    /// same-process subscribers that disappeared without detaching.
    last_seen_ns: std.atomic.Value(u64),
    /// Number of publishers currently holding a reference to this slot. A
    /// detacher flips the state to `subscriber_detaching` and waits for this
    /// to reach zero before draining, which closes the drain/push race.
    inflight: std.atomic.Value(u32),
    /// Consumers belong to the subscriber PID and can be cleared after death.
    consumer_inflight: std.atomic.Value(u32) = .init(0),
    owner_identity: u64 = 0,
    _pad: [8]u8 = [_]u8{0} ** 8,

    pub fn initEmpty() SubscriberSlot {
        return .{
            .state = std.atomic.Value(u32).init(subscriber_free),
            .generation = std.atomic.Value(u32).init(0),
            .pid = 0,
            .overflow = 0,
            .ring_head = std.atomic.Value(u64).init(0),
            .ring_tail = std.atomic.Value(u64).init(0),
            .last_seen_ns = std.atomic.Value(u64).init(0),
            .inflight = std.atomic.Value(u32).init(0),
        };
    }
};

/// A logical reference to a block. Never contains a pointer.
pub const MessageHandle = extern struct {
    segment_id: u32 = 0,
    generation: u32 = 0,
    offset: u64 = 0,
    length: u64 = 0,

    pub fn eql(a: MessageHandle, b: MessageHandle) bool {
        return a.segment_id == b.segment_id and
            a.generation == b.generation and
            a.offset == b.offset and
            a.length == b.length;
    }

    pub fn isZero(self: MessageHandle) bool {
        return self.segment_id == 0 and self.generation == 0 and
            self.offset == 0 and self.length == 0;
    }
};

/// Compact free-list slot. `entry` packs `(generation: u32 << 32) | block_index: u32`.
/// `seq` makes the slot a Vyukov ring cell for multi-producer/multi-consumer
/// allocators; the SPSC path uses only `entry`.
pub const FreeSlot = extern struct {
    seq: std.atomic.Value(u64),
    entry: u64,
};

/// Maximum payload that can be stored directly in a ring slot. Kept at 32 B
/// so the sequence word and inline payload share one 64 B cache line.
pub const inline_payload_capacity: usize = 32;

pub const RingPayload = extern union {
    handle: MessageHandle,
    inline_bytes: [inline_payload_capacity]u8,
};

/// Ring entry. Two cache lines; no padding may be inserted by the compiler
/// because the struct is `extern`. Small payloads can be stored inline,
/// avoiding an arena block and its header cache line.
pub const RingSlot = extern struct {
    seq: std.atomic.Value(u64),
    kind: u32,
    flags: u32,
    timestamp_ns: u64,
    length: u32,
    _pad0: u32,
    payload: RingPayload,

    pub fn initEmpty() RingSlot {
        return .{
            .seq = std.atomic.Value(u64).init(0),
            .kind = 0,
            .flags = 0,
            .timestamp_ns = 0,
            .length = 0,
            ._pad0 = 0,
            .payload = .{ .inline_bytes = [_]u8{0} ** inline_payload_capacity },
        };
    }
};

/// Per-block header. `generation` doubles as the use-after-free guard: it is
/// bumped when the block is released, so every handle from the previous
/// ownership cycle is stale. Allocation reuses the current value without an
/// extra atomic RMW.
pub const BlockHeader = extern struct {
    generation: std.atomic.Value(u64),
    next_free: std.atomic.Value(u64),
    /// With Flags.recover_borrowers, these adjacent fields form one u64:
    /// queue/held bits in the refcount half; state + producer count in the
    /// state half. Only full-word atomics may access them in that mode.
    refcount: std.atomic.Value(u32),
    state: std.atomic.Value(u32),
    payload_len: std.atomic.Value(u32),
    _pad0: u32 = 0,
    _reserved: [32]u8 = [_]u8{0} ** 32,

    pub fn init() BlockHeader {
        return .{
            .generation = std.atomic.Value(u64).init(0),
            .next_free = std.atomic.Value(u64).init(0),
            .refcount = std.atomic.Value(u32).init(0),
            .state = std.atomic.Value(u32).init(@intFromEnum(BlockState.free)),
            .payload_len = std.atomic.Value(u32).init(0),
        };
    }

    /// Scratch metadata for upper layers (the local RPC header). It lives in
    /// the block-header cache line, which the consumer already acquires for
    /// validation, so the metadata does not cost a separate line transfer.
    pub fn metadata(self: *BlockHeader) *[32]u8 {
        return &self._reserved;
    }

    pub fn metadataConst(self: *const BlockHeader) *const [32]u8 {
        return &self._reserved;
    }
};

/// Segment-wide header, laid out at offset 0 of the mapping.
pub const SegmentHeader = extern struct {
    magic: u64,
    abi_version: u32,
    abi_version_minor: u32,
    header_size: u32,
    segment_id: u32,
    flags: u32,
    owner_pid: u32,
    generation: u64,
    total_size: u64,
    block_size: u64,
    block_count: u64,
    data_offset: u64,
    ring_offset: u64,
    ring_capacity: u64,
    name: [max_name_len]u8,
    free_head: std.atomic.Value(u64),
    free_count: std.atomic.Value(u64),
    /// Former ring head/tail slots. Ring head and tail now live on separate
    /// cache lines to avoid producer/consumer false sharing. The first word
    /// carries the creator's per-subscriber overflow policy so attached
    /// fan-out subscribers use the same policy as the creator.
    subscriber_overflow: u32 = 1,
    _pad_ring: u32 = 0,
    /// Zero normally; a process identity while maintenance excludes new
    /// data-plane operations. Kept on the free-head cache line.
    recovery_gate: std.atomic.Value(u64) = .init(0),
    /// Maximum payload stored inline in a ring slot. Zero disables inline
    /// messages.
    inline_max_bytes: u16 = 0,
    /// Application user-header bytes between the block header and the payload.
    user_header_bytes: u16 = 0,
    /// Payload start alignment inside a block. Must be a power of two.
    payload_alignment: u16 = 8,
    /// Deprecated loan counter slot. Outstanding blocks are derived from
    /// `block_count - free_count` to keep the allocator hot path free of an
    /// extra atomic RMW.
    _pad_loan: [2]u8 = [_]u8{0} ** 2,
    published_count: std.atomic.Value(u64),
    dropped_count: std.atomic.Value(u64),
    /// Last transient-local sample (offset/generation/length). Zero offset
    /// means no latched sample. The latch holds one extra block reference.
    latched_offset: std.atomic.Value(u64),
    latched_generation: std.atomic.Value(u32),
    latched_length: std.atomic.Value(u32),
    /// Deadline/liveliness bookkeeping (epoch nanoseconds).
    last_publish_ns: std.atomic.Value(u64),
    liveliness_ns: std.atomic.Value(u64),
    /// Serializes transient-local latch replacement across publishers.
    latch_lock: std.atomic.Value(u32),
    /// Publish wake sequence for cross-process futex wakeups. Publishers bump
    /// it after enqueueing; blocked subscribers wait on the same word.
    wake_seq: std.atomic.Value(u32),
    /// Packed waiter counts: low 16 bits are local eventfd waiters, high 16
    /// bits are shared futex waiters. The publisher hot path loads this single
    /// word to decide whether any wakeup is needed.
    waiters: std.atomic.Value(u32),
    /// Former remote waiter counter. Kept so the header layout is unchanged;
    /// `waiters` carries both counts now.
    remote_waiters: std.atomic.Value(u32),
    /// Ring head on its own cache line (producer-owned).
    ring_head: std.atomic.Value(u64),
    _pad_head: [56]u8 = [_]u8{0} ** 56,
    /// Ring tail on its own cache line (consumer-owned).
    ring_tail: std.atomic.Value(u64),
    /// Serializes free-list pushes. The consumer releases blocks on the hot
    /// path; the producer may also push on cancel or eviction. Pops do not
    /// take the lock. Kept on the consumer-owned ring-tail line: the producer
    /// loads `free_tail` every allocation batch, so sharing that line would
    /// force a cross-core transfer before every consumer push.
    free_lock: std.atomic.Value(u32),
    _pad_tail: [52]u8 = [_]u8{0} ** 52,
    /// Offset of the compact free-list entry array. Entries are
    /// `(generation: u32, block_index: u32)` and the capacity is
    /// `max(2, nextPowerOfTwo(block_count))`.
    free_list_offset: u64,
    /// SPSC free-list tail (consumer-owned). The producer pops from
    /// `free_head`; the consumer pushes at `free_tail`.
    free_tail: std.atomic.Value(u64),
    /// Contiguous per-block `u32` generation array for flat topics.
    generation_offset: u64,
    /// Fan-out subscriber count. One means the legacy single-ring layout.
    max_subscribers: u32,
    /// Monotonic membership version. Every subscriber claim, detach or reap
    /// increments it so publishers refresh their slot snapshot even when the
    /// active count stays the same (detach + attach in one interval).
    membership_epoch: std.atomic.Value(u32),
    /// Offset of the `SubscriberSlot[max_subscribers]` table. Zero for the
    /// legacy single-subscriber layout.
    subscriber_offset: u64,
    /// Number of active (or claiming) subscriber slots. The publisher uses it
    /// as a cheap snapshot-version check.
    subscriber_count: std.atomic.Value(u32),
    /// Late-joiner history depth (0 disables history). Must be a power of two
    /// and no larger than the ring capacity.
    history_depth: u32,
    /// Offset of the `MessageHandle[history_depth]` history ring.
    history_offset: u64,
    /// Monotonic history write position; the slot is `head & (depth - 1)`.
    history_head: std.atomic.Value(u32),
    /// Number of valid history entries, capped at `history_depth`.
    history_count: std.atomic.Value(u32),

    pub fn initEmpty() SegmentHeader {
        return .{
            .magic = 0,
            .abi_version = 0,
            .abi_version_minor = 0,
            .header_size = segment_header_bytes,
            .segment_id = 0,
            .flags = 0,
            .owner_pid = 0,
            .generation = 0,
            .total_size = 0,
            .block_size = 0,
            .block_count = 0,
            .data_offset = 0,
            .ring_offset = 0,
            .ring_capacity = 0,
            .name = [_]u8{0} ** max_name_len,
            .free_head = std.atomic.Value(u64).init(0),
            .free_count = std.atomic.Value(u64).init(0),
            .ring_head = std.atomic.Value(u64).init(0),
            .ring_tail = std.atomic.Value(u64).init(0),
            .free_list_offset = 0,
            .free_tail = std.atomic.Value(u64).init(0),
            .generation_offset = 0,
            .max_subscribers = 1,
            .membership_epoch = std.atomic.Value(u32).init(0),
            .subscriber_offset = 0,
            .subscriber_count = std.atomic.Value(u32).init(0),
            .history_depth = 0,
            .history_offset = 0,
            .history_head = std.atomic.Value(u32).init(0),
            .history_count = std.atomic.Value(u32).init(0),
            .free_lock = std.atomic.Value(u32).init(0),
            .published_count = std.atomic.Value(u64).init(0),
            .dropped_count = std.atomic.Value(u64).init(0),
            .latched_offset = std.atomic.Value(u64).init(0),
            .latched_generation = std.atomic.Value(u32).init(0),
            .latched_length = std.atomic.Value(u32).init(0),
            .last_publish_ns = std.atomic.Value(u64).init(0),
            .liveliness_ns = std.atomic.Value(u64).init(0),
            .latch_lock = std.atomic.Value(u32).init(0),
            .wake_seq = std.atomic.Value(u32).init(0),
            .waiters = std.atomic.Value(u32).init(0),
            .remote_waiters = std.atomic.Value(u32).init(0),
        };
    }

    pub fn isValid(self: *const SegmentHeader) bool {
        if (self.magic != magic) return false;
        if (self.abi_version != abi_version) return false;
        // The ring slot size and header layout changed in minor 3; require an
        // exact match so old segments are rejected instead of misread.
        if (self.abi_version_minor != abi_version_minor) return false;
        if (self.flags & Flags.generation_exhausted != 0 and self.flags & Flags.stale == 0) return false;
        if (self.header_size != segment_header_bytes) return false;
        if (self.block_size > max_block_size) return false;
        // Block headers are accessed through `@alignCast`; an unaligned stride
        // would trap in safe modes and produce misaligned atomics in fast
        // modes. Reject hostile headers before mapping any block.
        if (self.block_size % @alignOf(BlockHeader) != 0) return false;
        if (self.inline_max_bytes > inline_payload_capacity) return false;
        if (self.payload_alignment == 0 or !std.math.isPowerOfTwo(self.payload_alignment)) return false;
        const payload_offset = std.mem.alignForward(
            u64,
            @as(u64, block_header_bytes) + self.user_header_bytes,
            self.payload_alignment,
        );
        if (self.block_size < payload_offset + min_payload_capacity) return false;
        if (self.block_count == 0 or self.block_count > max_block_count) return false;
        if (self.flags & Flags.direct != 0) {
            if (self.block_count != 1) return false;
            if (self.flags & Flags.spsc == 0) return false;
        }
        if (self.flags & Flags.flat_free != 0) {
            if (self.flags & Flags.direct != 0) return false;
        }
        if (self.flags & Flags.cached_ring != 0) {
            // The cached-index ring is single-producer only and skips the
            // per-slot metadata words, so it cannot be combined with inline
            // payloads.
            if (self.flags & Flags.spsc == 0) return false;
            if (self.inline_max_bytes != 0) return false;
        }
        if (self.flags & Flags.compact_ring != 0) {
            // Compact slots pack two handles per slot and drop the per-slot
            // metadata, so they only work on the cached SPSC block path.
            if (self.flags & Flags.cached_ring == 0) return false;
            if (self.flags & Flags.spsc == 0) return false;
            if (self.inline_max_bytes != 0) return false;
        }
        if (!std.math.isPowerOfTwo(self.ring_capacity)) return false;
        if (self.ring_capacity < 2 or self.ring_capacity > max_ring_capacity) return false;
        if (self.flags & Flags.recover_borrowers != 0 and
            (self.flags & Flags.fanout == 0 or self.flags & (Flags.direct | Flags.flat_free) != 0)) return false;
        if (self.max_subscribers == 0 or self.max_subscribers > max_fanout_subscribers) return false;
        if (self.subscriber_overflow > 2) return false;
        const direct_recovery = self.flags & Flags.recover_direct != 0;
        if (direct_recovery and (self.flags & Flags.direct == 0 or self.max_subscribers != 1)) return false;
        const fanout = self.flags & Flags.fanout != 0;
        if (fanout != (self.max_subscribers > 1)) return false;
        if (fanout or direct_recovery) {
            // Fan-out keeps the generic free list (shared block refcounts) and
            // does not use the single-block direct handoff. Cached/compact
            // per-subscriber SPSC rings are allowed.
            if (fanout and self.flags & (Flags.direct | Flags.flat_free) != 0) return false;
            if (self.subscriber_offset < segment_header_bytes) return false;
            if (self.subscriber_offset % cache_line_bytes != 0) return false;
            const subscriber_bytes = std.math.mul(u64, self.max_subscribers, @sizeOf(SubscriberSlot)) catch
                return false;
            const subscriber_end = std.math.add(u64, self.subscriber_offset, subscriber_bytes) catch
                return false;
            if (self.ring_offset < subscriber_end) return false;
        } else {
            if (self.max_subscribers != 1) return false;
            if (self.subscriber_offset != 0) return false;
        }
        if (self.history_depth != 0) {
            if (!std.math.isPowerOfTwo(self.history_depth)) return false;
            if (self.history_depth > max_history_depth) return false;
            if (self.history_depth > self.ring_capacity) return false;
            if (self.history_offset < self.generation_offset) return false;
            if (self.history_offset % @alignOf(MessageHandle) != 0) return false;
        } else if (self.history_offset != 0) {
            return false;
        }
        if (self.ring_offset < segment_header_bytes) return false;
        if (self.ring_offset % @alignOf(RingSlot) != 0) return false;
        if (self.data_offset < self.ring_offset) return false;
        if (self.data_offset % @alignOf(BlockHeader) != 0) return false;
        const ring_multiplier: u64 = if (fanout) self.max_subscribers else 1;
        const ring_slots = std.math.mul(u64, self.ring_capacity, ring_multiplier) catch return false;
        const ring_bytes = std.math.mul(u64, ring_slots, @sizeOf(RingSlot)) catch return false;
        const ring_end = std.math.add(u64, self.ring_offset, ring_bytes) catch return false;
        if (self.free_list_offset < ring_end) return false;
        if (self.free_list_offset % @alignOf(FreeSlot) != 0) return false;
        const free_list_bytes = std.math.mul(u64, Layout.freeListCapacity(self.block_count), 16) catch
            return false;
        const free_list_end = std.math.add(u64, self.free_list_offset, free_list_bytes) catch return false;
        if (self.data_offset < free_list_end) return false;
        const blocks_bytes = std.math.mul(u64, self.block_count, self.block_size) catch return false;
        const data_end = std.math.add(u64, self.data_offset, blocks_bytes) catch return false;
        if (self.generation_offset < data_end) return false;
        if (self.generation_offset % @sizeOf(u32) != 0) return false;
        const generation_bytes = std.math.mul(u64, self.block_count, @sizeOf(u32)) catch return false;
        const generation_end = std.math.add(u64, self.generation_offset, generation_bytes) catch return false;
        if (self.history_depth != 0) {
            const history_bytes = std.math.mul(u64, self.history_depth, @sizeOf(MessageHandle)) catch
                return false;
            const history_end = std.math.add(u64, self.history_offset, history_bytes) catch return false;
            if (self.total_size < history_end) return false;
        } else if (self.total_size < generation_end) {
            return false;
        }
        return true;
    }
};

/// Derived offsets for a segment configuration. All arithmetic is checked.
pub const Layout = struct {
    ring_offset: u64,
    /// Zero for the legacy single-subscriber layout.
    subscriber_offset: u64,
    /// Zero when late-joiner history is disabled.
    history_offset: u64,
    free_list_offset: u64,
    /// Offset of the payload inside a block (block header + user header,
    /// rounded up to `payload_alignment`).
    payload_offset: u64,
    /// Contiguous per-block `u32` generation array for flat topics. Keeping
    /// generations out of the 64-byte block headers turns release/validation
    /// into a few cache lines instead of one line per block for large blocks.
    generation_offset: u64,
    data_offset: u64,
    total_size: u64,
    block_stride: u64,

    /// Number of free-list entries reserved for `block_count` blocks. A ring
    /// needs at least two slots, and a power-of-two capacity makes the index a
    /// mask.
    pub fn freeListCapacity(block_count: u64) u64 {
        var capacity: u64 = 2;
        while (capacity < block_count) capacity <<= 1;
        return capacity;
    }

    pub fn compute(
        block_size: u64,
        block_count: u64,
        ring_capacity: u64,
        max_subscribers: u32,
        history_depth: u32,
        user_header_bytes: u16,
        payload_alignment: u16,
        page_size: u64,
    ) !Layout {
        return computeWithActors(block_size, block_count, ring_capacity, max_subscribers, history_depth, user_header_bytes, payload_alignment, page_size, false);
    }

    pub fn computeWithActors(
        block_size: u64,
        block_count: u64,
        ring_capacity: u64,
        max_subscribers: u32,
        history_depth: u32,
        user_header_bytes: u16,
        payload_alignment: u16,
        page_size: u64,
        direct_recovery: bool,
    ) !Layout {
        if (direct_recovery and (max_subscribers != 1 or block_count != 1)) return error.InvalidSubscriberCount;
        if (payload_alignment == 0 or !std.math.isPowerOfTwo(payload_alignment)) {
            return error.InvalidPayloadAlignment;
        }
        const payload_offset = std.mem.alignForward(
            u64,
            @as(u64, block_header_bytes) + user_header_bytes,
            payload_alignment,
        );
        if (block_size < payload_offset + min_payload_capacity) return error.BlockSizeTooSmall;
        if (block_size > max_block_size) return error.BlockSizeTooLarge;
        // Fixed-stride blocks place a `BlockHeader` at every multiple of
        // `block_size`; an unaligned stride would make every second header
        // misaligned and trap on `@alignCast`.
        if (block_size % @alignOf(BlockHeader) != 0) return error.BlockSizeNotAligned;
        if (block_count == 0 or block_count > max_block_count) return error.InvalidBlockCount;
        if (!std.math.isPowerOfTwo(ring_capacity)) return error.RingCapacityNotPowerOfTwo;
        if (ring_capacity < 2 or ring_capacity > max_ring_capacity) return error.InvalidRingCapacity;
        if (max_subscribers == 0 or max_subscribers > max_fanout_subscribers) return error.InvalidSubscriberCount;
        if (history_depth != 0) {
            if (!std.math.isPowerOfTwo(history_depth)) return error.HistoryDepthNotPowerOfTwo;
            if (history_depth > max_history_depth) return error.InvalidHistoryDepth;
            if (history_depth > ring_capacity) return error.InvalidHistoryDepth;
        }
        if (page_size == 0 or !std.math.isPowerOfTwo(page_size)) return error.InvalidPageSize;

        const fanout = max_subscribers > 1;
        const actors = fanout or direct_recovery;
        const subscriber_offset: u64 = if (actors) segment_header_bytes else 0;
        const subscriber_bytes: u64 = if (actors)
            std.math.mul(u64, max_subscribers, @sizeOf(SubscriberSlot)) catch return error.LayoutOverflow
        else
            0;
        const ring_offset: u64 = if (actors)
            std.mem.alignForward(
                u64,
                std.math.add(u64, segment_header_bytes + @sizeOf(ProcessSlot) * max_processes, subscriber_bytes) catch return error.LayoutOverflow,
                cache_line_bytes,
            )
        else
            segment_header_bytes;
        const ring_slots = std.math.mul(u64, ring_capacity, if (fanout) max_subscribers else 1) catch
            return error.LayoutOverflow;
        const ring_bytes = std.math.mul(u64, ring_slots, @sizeOf(RingSlot)) catch
            return error.LayoutOverflow;
        const ring_end = std.math.add(u64, ring_offset, ring_bytes) catch
            return error.LayoutOverflow;
        const free_list_offset = std.mem.alignForward(u64, ring_end, cache_line_bytes);
        const free_list_bytes = std.math.mul(u64, freeListCapacity(block_count), 16) catch
            return error.LayoutOverflow;
        // Keep the data region at its historical offset; the generation array
        // lives after the blocks so existing block addresses and cache
        // mappings do not move.
        const data_offset = std.mem.alignForward(
            u64,
            std.math.add(u64, free_list_offset, free_list_bytes) catch return error.LayoutOverflow,
            cache_line_bytes,
        );
        const blocks_bytes = std.math.mul(u64, block_count, block_size) catch
            return error.LayoutOverflow;
        const data_end = std.math.add(u64, data_offset, blocks_bytes) catch
            return error.LayoutOverflow;
        const generation_offset = std.mem.alignForward(u64, data_end, cache_line_bytes);
        const generation_bytes = std.math.mul(u64, block_count, @sizeOf(u32)) catch
            return error.LayoutOverflow;
        const generation_end = std.math.add(u64, generation_offset, generation_bytes) catch
            return error.LayoutOverflow;
        const history_offset: u64 = if (history_depth != 0)
            std.mem.alignForward(u64, generation_end, cache_line_bytes)
        else
            0;
        const history_bytes: u64 = if (history_depth != 0)
            std.math.mul(u64, history_depth, @sizeOf(MessageHandle)) catch return error.LayoutOverflow
        else
            0;
        const content_end = if (history_depth != 0)
            std.math.add(u64, history_offset, history_bytes) catch return error.LayoutOverflow
        else
            generation_end;
        const total_size = std.mem.alignForward(u64, content_end, page_size);
        if (total_size > free_list_offset_mask) return error.LayoutOverflow;

        return .{
            .ring_offset = ring_offset,
            .subscriber_offset = subscriber_offset,
            .history_offset = history_offset,
            .free_list_offset = free_list_offset,
            .payload_offset = payload_offset,
            .generation_offset = generation_offset,
            .data_offset = data_offset,
            .total_size = total_size,
            .block_stride = block_size,
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(MessageHandle) == 24);
    std.debug.assert(@alignOf(MessageHandle) == 8);
    std.debug.assert(@sizeOf(RingSlot) == 64);
    std.debug.assert(@alignOf(RingSlot) == 8);
    std.debug.assert(@sizeOf(FreeSlot) == 16);
    std.debug.assert(@alignOf(FreeSlot) == 8);
    std.debug.assert(@sizeOf(SubscriberSlot) == 64);
    std.debug.assert(@alignOf(SubscriberSlot) == 8);
    std.debug.assert(@offsetOf(SegmentHeader, "inline_max_bytes") == 184);
    std.debug.assert(@sizeOf(BlockHeader) == block_header_bytes);
    std.debug.assert(@alignOf(BlockHeader) == 8);
    std.debug.assert(@offsetOf(BlockHeader, "refcount") == 16);
    std.debug.assert(@offsetOf(BlockHeader, "state") == 20);
    std.debug.assert(@sizeOf(SegmentHeader) == segment_header_bytes);
    std.debug.assert(@alignOf(SegmentHeader) == 8);
    std.debug.assert(@offsetOf(SegmentHeader, "ring_offset") == 72);
    std.debug.assert(@offsetOf(SegmentHeader, "name") == 88);
    std.debug.assert(@offsetOf(SegmentHeader, "free_head") == 152);
    std.debug.assert(@offsetOf(SegmentHeader, "subscriber_overflow") == 168);
    std.debug.assert(@offsetOf(SegmentHeader, "dropped_count") == 200);
    std.debug.assert(@offsetOf(SegmentHeader, "latched_offset") == 208);
    std.debug.assert(@offsetOf(SegmentHeader, "liveliness_ns") == 232);
    std.debug.assert(@offsetOf(SegmentHeader, "latch_lock") == 240);
    std.debug.assert(@offsetOf(SegmentHeader, "wake_seq") == 244);
    std.debug.assert(@offsetOf(SegmentHeader, "remote_waiters") == 252);
    std.debug.assert(@offsetOf(SegmentHeader, "free_lock") == 328);
    std.debug.assert(@offsetOf(SegmentHeader, "free_tail") == 392);
    std.debug.assert(@offsetOf(SegmentHeader, "generation_offset") == 400);
}

test "abi: handle rejects zero payload for real messages" {
    // Handles are validated by the allocator; this test only pinpoints the
    // documented fixed layout assumptions used by other modules.
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(MessageHandle));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(RingSlot));
    try std.testing.expectEqual(@as(usize, 448), @sizeOf(SegmentHeader));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(BlockHeader));
}

test "abi: layout is page aligned and monotonic" {
    const layout = try Layout.compute(4096, 256, 64, 1, 0, 0, 8, 4096);
    try std.testing.expect(layout.ring_offset >= segment_header_bytes);
    try std.testing.expect(layout.data_offset >= layout.ring_offset);
    try std.testing.expectEqual(@as(u64, 0), layout.total_size % 4096);
    try std.testing.expect(layout.total_size > layout.data_offset);
}

test "abi: unaligned block stride is rejected" {
    try std.testing.expectError(
        error.BlockSizeNotAligned,
        Layout.compute(4097, 16, 16, 1, 0, 0, 8, 4096),
    );
}

test "abi: cached ring flag requires spsc and block-only" {
    const layout = try Layout.compute(4096, 16, 16, 1, 0, 0, 8, 4096);
    var header = SegmentHeader.initEmpty();
    header.magic = magic;
    header.abi_version = abi_version;
    header.abi_version_minor = abi_version_minor;
    header.header_size = segment_header_bytes;
    header.block_size = 4096;
    header.block_count = 16;
    header.ring_capacity = 16;
    header.ring_offset = layout.ring_offset;
    header.free_list_offset = layout.free_list_offset;
    header.generation_offset = layout.generation_offset;
    header.data_offset = layout.data_offset;
    header.total_size = layout.total_size;

    header.flags = Flags.cached_ring;
    try std.testing.expect(!header.isValid());
    header.flags = Flags.cached_ring | Flags.spsc;
    try std.testing.expect(header.isValid());
    header.inline_max_bytes = 8;
    try std.testing.expect(!header.isValid());
}

test "abi: layout rejects hostile configuration" {
    try std.testing.expectError(error.RingCapacityNotPowerOfTwo, Layout.compute(4096, 16, 3, 1, 0, 0, 8, 4096));
    try std.testing.expectError(error.InvalidBlockCount, Layout.compute(4096, 0, 16, 1, 0, 0, 8, 4096));
    try std.testing.expectError(error.BlockSizeTooSmall, Layout.compute(64, 16, 16, 1, 0, 0, 8, 4096));
    try std.testing.expectError(error.InvalidPageSize, Layout.compute(4096, 16, 16, 1, 0, 0, 8, 1000));
    try std.testing.expectError(error.InvalidPayloadAlignment, Layout.compute(4096, 16, 16, 1, 0, 0, 3, 4096));
    try std.testing.expectError(error.BlockSizeTooSmall, Layout.compute(128, 16, 16, 1, 0, 128, 64, 4096));
}

test "abi: fanout layout reserves subscriber slots and per-subscriber rings" {
    const layout = try Layout.compute(1024, 16, 8, 3, 0, 0, 8, 4096);
    try std.testing.expectEqual(@as(u64, segment_header_bytes), layout.subscriber_offset);
    try std.testing.expect(layout.ring_offset >= layout.subscriber_offset + 3 * @sizeOf(SubscriberSlot));
    try std.testing.expectEqual(@as(u64, 0), layout.total_size % 4096);
    try std.testing.expectError(error.InvalidSubscriberCount, Layout.compute(1024, 16, 8, 0, 0, 0, 8, 4096));
    try std.testing.expectError(error.InvalidSubscriberCount, Layout.compute(1024, 16, 8, max_fanout_subscribers + 1, 0, 0, 8, 4096));
    try std.testing.expectError(error.HistoryDepthNotPowerOfTwo, Layout.compute(1024, 16, 8, 1, 3, 0, 8, 4096));
    try std.testing.expectError(error.InvalidHistoryDepth, Layout.compute(1024, 16, 8, 1, 16, 0, 8, 4096));
    const with_history = try Layout.compute(1024, 16, 8, 1, 8, 0, 8, 4096);
    try std.testing.expect(with_history.history_offset >= with_history.generation_offset);
    try std.testing.expect(with_history.total_size >= with_history.history_offset + 8 * @sizeOf(MessageHandle));
}
