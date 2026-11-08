//! Topic data plane: loan -> publish -> take -> release over a shared-memory
//! segment and ring.
//!
//! The queue owns one reference per published block. `take` transfers that
//! reference to the subscriber, and `release` drops it. Dropping a sample due
//! to overflow releases the queue reference immediately. Every operation
//! validates the handle before touching shared memory.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const qos_mod = @import("../core/qos.zig");
const wakeup = @import("../ipc/wakeup.zig");
const Segment = @import("segment.zig").Segment;
const segment_mod = @import("segment.zig");
const allocator_mod = @import("allocator.zig");
const ring_mod = @import("ring.zig");
const Arena = allocator_mod.Arena;
const Ring = ring_mod.Ring;
const RingEntry = ring_mod.Entry;

/// Maximum number of samples moved by one batched publish/take call.
const max_batch = 128;

/// A timestamp is only observable when a deadline, lifespan or liveliness
/// lease is configured. Automatic liveliness without a lease cannot expire
/// anything, so the default QoS keeps the publish path free of clock_gettime.
fn qosNeedsTimestamp(qos: qos_mod.Qos) bool {
    return qos.lifespan_ns != null or
        qos.deadline_ns != null or
        (qos.liveliness == .automatic and qos.liveliness_lease_ns != null);
}

pub const Error = error{
    InvalidState,
    InvalidConfiguration,
    PayloadTooLarge,
    NotPublished,
    QueueFull,
    DeadlineMissed,
    InvalidDepth,
    InvalidDeadline,
    InvalidLifespan,
    InvalidLivelinessLease,
    TooManySubscribers,
    NotFanout,
} || allocator_mod.Error || ring_mod.Error || segment_mod.Error || wakeup.Error;

pub const CreateConfig = struct {
    name: []const u8 = "commz.topic",
    segment_id: u32 = 0,
    block_size: u64 = 4096,
    block_count: u64 = 256,
    ring_capacity: u64 = 64,
    qos: qos_mod.Qos = .{},
    /// Single-producer/single-consumer ring fast path. The caller must
    /// guarantee exactly one publisher and one subscriber for the lifetime of
    /// the topic.
    spsc: bool = false,
    /// Update free/published statistics counters. Disable for latency-critical
    /// topics that do not need `Topic.stats()`.
    track_stats: bool = true,
    /// Maximum payload stored inline in a ring slot (0 disables inline).
    inline_max_bytes: u16 = 0,
    /// Application user-header bytes between the block header and payload.
    user_header_bytes: u16 = 0,
    /// Payload start alignment inside a block. Must be a power of two.
    payload_alignment: u16 = 8,
    /// Prefault the segment mapping at creation.
    prefault: bool = false,
    /// Best-effort `mlock` of the segment mapping.
    lock_memory: bool = false,
    /// Opt-in latency fast path for topics that are never attached by another
    /// process. For flat SPSC topics the per-sample generation check is skipped
    /// until `markShared` is called; attach always restores full validation.
    /// Only safe when no peer can forge handles, i.e. same-process ping-pong.
    trusted_local: bool = false,
    /// Fan-out subscriber slots. One keeps the legacy single-queue topic; more
    /// than one gives every subscriber its own ring, so each subscriber
    /// receives every published sample. Fan-out topics use the generic ring
    /// and free-list paths (no direct/flat/cached/compact fast paths).
    max_subscribers: u32 = 1,
    /// Overflow policy applied per subscriber when its ring is full. `block`
    /// is treated as `drop_newest` for fan-out because one slow subscriber
    /// must not stall delivery to the others.
    subscriber_overflow: qos_mod.OverflowPolicy = .drop_oldest,
    /// Number of recent samples replayed to a late-joining subscriber. Zero
    /// disables history. Must be a power of two and no larger than
    /// `ring_capacity`.
    history_depth: u32 = 0,
};

pub const PublishResult = union(enum) {
    published,
    dropped_newest,
    dropped_oldest,
    would_block,
};

pub const LoanState = enum {
    loaned,
    published,
    cancelled,
    dropped,
};

pub const Loan = struct {
    topic: *Topic,
    handle: abi.MessageHandle,
    payload: []u8,
    state: LoanState = .loaned,
    /// Block header for loans created by this publisher; allows `publish` to
    /// skip re-validation.
    block: ?*abi.BlockHeader = null,

    /// Set the logical payload length. The capacity is fixed by the block size.
    pub fn setLength(self: *Loan, length: u64) Error!void {
        if (self.state != .loaned) return error.InvalidState;
        if (length > self.payload.len) return error.PayloadTooLarge;
        self.handle.length = length;
    }

    /// View of the logical payload after `setLength`.
    pub fn slice(self: *Loan) []u8 {
        return self.payload[0..@intCast(self.handle.length)];
    }

    pub fn capacity(self: *const Loan) usize {
        return self.payload.len;
    }

    /// Application user header for this loan. Empty when the topic was created
    /// without a user header.
    pub fn userHeader(self: *Loan) []u8 {
        return self.topic.arena.userHeaderAt(self.handle.offset);
    }
};

pub const Received = struct {
    topic: *Topic,
    handle: abi.MessageHandle,
    payload: []const u8,
    kind: abi.MessageKind,
    flags: u32,
    timestamp_ns: u64,
    released: bool = false,
    /// Block header for block-backed samples; lets release skip validation.
    block: ?*abi.BlockHeader = null,

    /// Release the sample. Inline samples are copied into the subscriber's
    /// scratch buffer and need no block release.
    pub fn release(self: *Received) void {
        if (self.released) return;
        self.released = true;
        if (self.kind == .inline_payload) return;
        if (self.block) |block| {
            if (builtin.mode == .Debug) {
                const checked: ?*abi.BlockHeader = self.topic.arena.validate(self.handle) catch null;
                std.debug.assert(checked == block);
            }
            self.topic.arena.releaseBlock(block, self.handle) catch {};
        } else {
            self.topic.arena.release(self.handle) catch {};
        }
    }

    /// Application user header for this sample. Empty for inline samples or a
    /// topic created without a user header.
    pub fn userHeader(self: *const Received) []const u8 {
        if (self.kind == .inline_payload) return &.{};
        return self.topic.arena.userHeaderAtConst(self.handle.offset);
    }

    /// Release a batch of samples from the same topic with one free-list CAS
    /// when possible. Inline samples are no-ops.
    pub fn releaseBatch(samples: []Received) void {
        if (samples.len == 0) return;
        const topic = samples[0].topic;

        // Flat topics own a single reference per block, so the block can be
        // released in the same pass that collects the free-list entries. This
        // avoids the intermediate block/handle arrays of the generic path.
        if (topic.arena.flat) {
            var entries: [64]u64 = undefined;
            var count: usize = 0;
            for (samples) |*sample| {
                if (sample.released) continue;
                sample.released = true;
                if (sample.kind == .inline_payload) continue;

                const block = sample.block orelse {
                    sample.topic.arena.release(sample.handle) catch {};
                    continue;
                };
                if (sample.topic != topic) {
                    sample.topic.arena.release(sample.handle) catch {};
                    continue;
                }
                entries[count] = topic.arena.releaseFlatBlockEntry(block);
                count += 1;
                if (count == entries.len) {
                    topic.arena.pushFreeEntries(entries[0..count]);
                    count = 0;
                }
            }
            if (count > 0) topic.arena.pushFreeEntries(entries[0..count]);
            return;
        }

        var blocks: [64]*abi.BlockHeader = undefined;
        var handles: [64]abi.MessageHandle = undefined;
        var count: usize = 0;

        for (samples) |*sample| {
            if (sample.released) continue;
            sample.released = true;
            if (sample.kind == .inline_payload) continue;

            if (sample.topic != topic or sample.block == null) {
                sample.topic.arena.release(sample.handle) catch {};
                continue;
            }
            if (count < handles.len) {
                blocks[count] = sample.block.?;
                handles[count] = sample.handle;
                count += 1;
            } else {
                sample.topic.arena.release(sample.handle) catch {};
            }
        }
        if (count > 0) _ = topic.arena.releaseBlocks(blocks[0..count], handles[0..count]);
    }
};

pub const Stats = struct {
    segment_id: u32,
    segment_generation: u64,
    block_count: u64,
    block_size: u64,
    free_blocks: u64,
    outstanding_blocks: u64,
    published_total: u64,
    dropped_total: u64,
    queued: u64,
    ring_capacity: u64,
};

pub const Topic = struct {
    allocator: std.mem.Allocator,
    segment: Segment,
    header: *abi.SegmentHeader,
    arena: Arena,
    ring: Ring,
    qos: qos_mod.Qos,
    inline_max_bytes: u16,
    /// Single-block direct handoff: the block state is the queue, so the ring
    /// is not touched on the hot path.
    direct: bool = false,
    /// Cached-index SPSC ring: the producer caches the consumer tail and the
    /// consumer caches the producer head, so slots do not need per-slot
    /// sequence words. Enabled only when neither side pops on the publisher
    /// side (`keep_all`, non-`drop_oldest`).
    cached_ring: bool = false,
    /// Compact cached ring: two handles per 64-byte slot, no per-slot
    /// metadata. Requires the cached SPSC block path and a QoS that does not
    /// consume timestamps.
    compact_ring: bool = false,
    /// Multi-KiB blocks: the consumer prefetches block headers a few samples
    /// ahead because the block stride defeats the hardware prefetcher. Cached
    /// at create/attach so the hot path avoids a shared-memory load. Flat SPSC
    /// topics disable it: their generations live in a contiguous array, so
    /// validation never reads the block header.
    prefetch_block_headers: bool = false,
    /// Local pollable wakeup. Present for topics created in this process;
    /// attached topics fall back to the shared-memory futex word until
    /// cross-process eventfd passing is implemented.
    wake_event: ?wakeup.EventFd = null,
    /// Fan-out topic: every subscriber has its own ring and receives every
    /// sample. `max_subscribers` is one for the legacy single-queue layout.
    fanout: bool = false,
    max_subscribers: u32 = 1,
    subscriber_overflow: qos_mod.OverflowPolicy = .drop_oldest,
    history_depth: u32 = 0,

    /// Direct handoff is only safe for a single block with a single producer
    /// and consumer, no history/overflow bookkeeping and no lifespan. Inline
    /// storage is ignored on direct topics: the block handoff is cheaper than
    /// the ring inline path, so `publishSlice` always uses the block path.
    fn directEligible(config: CreateConfig) bool {
        return config.block_count == 1 and
            config.spsc and
            config.qos.history == .keep_all and
            config.qos.overflow == .block and
            config.qos.durability != .transient_local and
            config.qos.lifespan_ns == null;
    }

    /// Create a topic in a fresh memfd segment. The returned pointer is stable;
    /// endpoints keep a borrowed reference to it.
    pub fn create(allocator: std.mem.Allocator, config: CreateConfig) Error!*Topic {
        return createInternal(allocator, config, null);
    }

    /// Create a topic in a named POSIX shared-memory segment. The registry is
    /// responsible for unlinking the name when the owner exits.
    pub fn createNamed(allocator: std.mem.Allocator, config: CreateConfig, shm_name: []const u8) Error!*Topic {
        return createInternal(allocator, config, shm_name);
    }

    fn createInternal(allocator: std.mem.Allocator, config: CreateConfig, named_shm: ?[]const u8) Error!*Topic {
        try config.qos.validate();
        if (config.inline_max_bytes > abi.inline_payload_capacity) return error.InvalidConfiguration;
        if (config.max_subscribers == 0 or config.max_subscribers > abi.max_fanout_subscribers) {
            return error.InvalidConfiguration;
        }
        if (config.history_depth != 0) {
            if (!std.math.isPowerOfTwo(config.history_depth)) return error.InvalidConfiguration;
            if (config.history_depth > abi.max_history_depth) return error.InvalidConfiguration;
            if (config.history_depth > config.ring_capacity) return error.InvalidConfiguration;
        }

        const fanout = config.max_subscribers > 1;
        // Fan-out needs one ring per subscriber and a shared block refcount,
        // so the single-reference fast paths do not apply. The first fan-out
        // implementation uses the generic ring/free-list path.
        const direct = !fanout and directEligible(config);
        // Volatile SPSC topics use the compact free-list array: the producer
        // pops, the consumer pushes, and publish does not write the block
        // header. Direct topics keep their own single-block state machine.
        const flat_free = !fanout and !direct and config.qos.durability != .transient_local;
        // Cached indices skip the per-slot sequence word, but the inline
        // single-message path is dominated by the payload copy and the extra
        // cache bookkeeping regresses it. Restrict the mode to block-backed
        // topics; direct topics never touch the ring anyway.
        const cached_ring = config.spsc and
            config.inline_max_bytes == 0 and
            config.qos.history == .keep_all and
            config.qos.overflow != .drop_oldest;
        // Block-only cached rings can pack two handles per slot when no QoS
        // feature consumes the per-sample timestamp. Fan-out compact rings
        // cannot be evicted by the publisher (the subscriber owns the ring),
        // so only drop-newest/block policies use them.
        const compact_ring = cached_ring and
            !qosNeedsTimestamp(config.qos) and
            (!fanout or config.subscriber_overflow != .drop_oldest);

        const topic = try allocator.create(Topic);
        errdefer allocator.destroy(topic);

        topic.* = undefined;
        topic.allocator = allocator;
        topic.wake_event = null;
        topic.direct = direct;
        topic.cached_ring = cached_ring;
        topic.compact_ring = compact_ring;
        topic.fanout = fanout;
        topic.max_subscribers = config.max_subscribers;
        topic.subscriber_overflow = config.subscriber_overflow;
        topic.history_depth = config.history_depth;
        // Flat SPSC topics validate against the contiguous generation array
        // and release without touching block headers, so header prefetching
        // only costs instructions there. Flat MPMC keeps per-block header
        // generations (to avoid false sharing) and still benefits from it.
        const flat_spsc = flat_free and config.spsc;
        topic.prefetch_block_headers =
            !flat_spsc and config.block_size >= 4096 and config.block_size <= 65536;
        const segment_config = segment_mod.Config{
            .name = config.name,
            .segment_id = config.segment_id,
            .block_size = config.block_size,
            .block_count = config.block_count,
            .ring_capacity = config.ring_capacity,
            .spsc = config.spsc,
            .direct = direct,
            .flat_free = flat_free,
            .cached_ring = cached_ring,
            .compact_ring = compact_ring,
            .track_stats = config.track_stats,
            .inline_max_bytes = config.inline_max_bytes,
            .user_header_bytes = config.user_header_bytes,
            .payload_alignment = config.payload_alignment,
            .max_subscribers = config.max_subscribers,
            .history_depth = config.history_depth,
            .prefault = config.prefault,
            .lock_memory = config.lock_memory,
        };
        topic.segment = if (named_shm) |shm_name|
            try Segment.createNamed(config.name, shm_name, segment_config)
        else
            try Segment.create(segment_config);
        errdefer topic.segment.deinit();
        topic.header = topic.segment.header;
        topic.arena = Arena.init(&topic.segment);
        topic.arena.single_ref = !fanout and
            (direct or flat_free or config.qos.durability != .transient_local);
        // Only the creator can opt into the local fast path; attached topics
        // leave `trusted_local` false and always validate generations.
        topic.arena.trusted_local = config.trusted_local;
        topic.ring = try Ring.init(&topic.segment);
        topic.qos = config.qos;
        topic.inline_max_bytes = config.inline_max_bytes;
        // Eventfd is a local optimization; the futex word still provides
        // cross-process wakeups when it is unavailable.
        topic.wake_event = wakeup.EventFd.init() catch null;
        return topic;
    }

    /// Attach to a segment received over a control plane. The topic takes
    /// ownership of `fd` on success.
    pub fn attach(allocator: std.mem.Allocator, fd: std.posix.fd_t, qos: qos_mod.Qos) Error!*Topic {
        const segment = try Segment.attach(fd);
        return attachFromSegment(allocator, segment, qos);
    }

    /// Attach to a named POSIX shared-memory segment.
    pub fn attachNamed(allocator: std.mem.Allocator, shm_name: []const u8, qos: qos_mod.Qos) Error!*Topic {
        const segment = try Segment.attachNamed(shm_name);
        return attachFromSegment(allocator, segment, qos);
    }

    fn attachFromSegment(allocator: std.mem.Allocator, segment_in: Segment, qos: qos_mod.Qos) Error!*Topic {
        try qos.validate();
        var segment = segment_in;
        const topic = allocator.create(Topic) catch |err| {
            segment.deinit();
            return err;
        };
        errdefer allocator.destroy(topic);

        topic.* = undefined;
        topic.allocator = allocator;
        topic.wake_event = null;
        topic.segment = segment;
        errdefer topic.segment.deinit();
        topic.header = topic.segment.header;
        topic.direct = topic.header.flags & abi.Flags.direct != 0;
        topic.cached_ring = topic.header.flags & abi.Flags.cached_ring != 0;
        topic.compact_ring = topic.header.flags & abi.Flags.compact_ring != 0;
        topic.fanout = topic.header.flags & abi.Flags.fanout != 0;
        topic.max_subscribers = topic.header.max_subscribers;
        topic.subscriber_overflow = .drop_oldest;
        topic.history_depth = topic.header.history_depth;
        // A compact ring stores no timestamps, so the attached QoS must not
        // require them.
        if (topic.compact_ring and qosNeedsTimestamp(qos)) return error.InvalidConfiguration;
        const flat_spsc = (topic.header.flags & abi.Flags.flat_free != 0) and
            (topic.header.flags & abi.Flags.spsc != 0);
        topic.prefetch_block_headers = !flat_spsc and
            topic.header.block_size >= 4096 and topic.header.block_size <= 65536;
        topic.arena = Arena.init(&topic.segment);
        topic.arena.single_ref = !topic.fanout and
            (topic.direct or topic.arena.flat or qos.durability != .transient_local);
        topic.ring = try Ring.init(&topic.segment);
        topic.qos = qos;
        topic.inline_max_bytes = topic.header.inline_max_bytes;
        topic.markShared();
        return topic;
    }

    /// Attach to a segment and adopt a wakeup eventfd received over the control
    /// plane. The topic takes ownership of both descriptors on success.
    pub fn attachWithWake(
        allocator: std.mem.Allocator,
        fd: std.posix.fd_t,
        wake_fd: std.posix.fd_t,
        qos: qos_mod.Qos,
    ) Error!*Topic {
        const topic = try attach(allocator, fd, qos);
        topic.wake_event = .{ .fd = wake_fd };
        return topic;
    }

    pub fn deinit(self: *Topic) void {
        if (self.wake_event) |*event| event.deinit();
        self.segment.deinit();
        self.allocator.destroy(self);
    }

    pub fn name(self: *const Topic) []const u8 {
        return self.segment.name();
    }

    pub fn segmentId(self: *const Topic) u32 {
        return self.segment.segmentId();
    }

    pub fn segmentFd(self: *const Topic) std.posix.fd_t {
        return self.segment.fd;
    }

    /// Mark the segment as shared across processes. Waiters then use the
    /// shared futex path instead of a process-local eventfd.
    pub fn markShared(self: *Topic) void {
        const old = @atomicLoad(u32, &self.header.flags, .acquire);
        @atomicStore(u32, &self.header.flags, old | abi.Flags.shared, .release);
    }

    pub fn isShared(self: *const Topic) bool {
        return @atomicLoad(u32, &self.header.flags, .acquire) & abi.Flags.shared != 0;
    }

    pub fn publisher(self: *Topic) Publisher {
        return .{ .topic = self };
    }

    /// Legacy single-subscriber endpoint. Fan-out topics must use
    /// `subscribe()` so each subscriber gets its own slot and ring.
    pub fn subscriber(self: *Topic) Subscriber {
        return .{ .topic = self, .ring = self.ring };
    }

    /// Bind a `Ring` to one fan-out subscriber slot.
    fn ringForSlot(self: *Topic, slot_index: u32) Ring {
        const slot = &self.segment.subscriberSlots()[slot_index];
        return Ring.initAt(
            &self.segment,
            &slot.ring_head,
            &slot.ring_tail,
            self.segment.ringSlotsAt(slot_index),
            self.header.ring_capacity,
            self.header.flags & abi.Flags.spsc != 0,
            self.compact_ring,
        ) catch unreachable;
    }

    /// Claim a subscriber slot. On a fan-out topic every subscriber owns an
    /// independent ring and receives every published sample. The caller must
    /// call `Subscriber.deinit` when done so the slot can be reused.
    pub fn subscribe(self: *Topic) Error!Subscriber {
        if (!self.fanout) return self.subscriber();

        const slots = self.segment.subscriberSlots();
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            var index: u32 = 0;
            while (index < self.max_subscribers) : (index += 1) {
                const slot = &slots[index];
                if (slot.state.load(.acquire) != abi.subscriber_free) continue;
                if (slot.state.cmpxchgWeak(abi.subscriber_free, abi.subscriber_claiming, .acq_rel, .acquire) != null) {
                    continue;
                }
                const generation = slot.generation.load(.monotonic) +% 1;
                slot.generation.store(generation, .release);
                slot.pid = platform.pid();
                slot.overflow = @intFromEnum(self.subscriber_overflow);
                slot.last_seen_ns.store(platform.epochNanos(), .release);
                slot.ring_head.store(0, .monotonic);
                slot.ring_tail.store(0, .monotonic);
                Ring.resetSlots(self.segment.ringSlotsAt(index), self.header.ring_capacity);

                var endpoint = Subscriber{
                    .topic = self,
                    .ring = self.ringForSlot(index),
                    .slot_index = index,
                    .slot_generation = generation,
                    .fanout = true,
                };
                self.replayHistory(&endpoint) catch {};
                // Only now can the publisher start pushing live samples: the
                // replay had a single producer (this subscriber). The count
                // increment after the state store makes the publisher refresh
                // its snapshot on the next publish.
                slot.state.store(abi.subscriber_active, .release);
                _ = self.header.subscriber_count.fetchAdd(1, .acq_rel);
                return endpoint;
            }
            _ = self.reapDeadSubscribers();
        }
        return error.TooManySubscribers;
    }

    /// Replay the last `history_depth` samples into a claiming subscriber's
    /// ring. Called before the slot becomes active, so the ring has one
    /// producer.
    fn replayHistory(self: *Topic, endpoint: *Subscriber) Error!void {
        const depth = self.header.history_depth;
        if (depth == 0) return;
        const entries = self.segment.historyEntries();
        const count = @min(self.header.history_count.load(.acquire), depth);
        if (count == 0) return;
        const head = self.header.history_head.load(.acquire);
        const start = head -% count;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const handle = entries[(start +% i) & (depth - 1)];
            if (handle.isZero()) continue;
            self.arena.retain(handle) catch continue;
            endpoint.ring.tryPush(&.{
                .handle = handle,
                .kind = .data,
                .flags = 0,
                .timestamp_ns = 0,
            }) catch {
                self.arena.release(handle) catch {};
            };
        }
    }

    /// Reclaim subscriber slots whose owner process died or whose same-process
    /// subscriber stopped heartbeating. Queued samples are released.
    pub fn reapDeadSubscribers(self: *Topic) usize {
        if (!self.fanout) return 0;
        const slots = self.segment.subscriberSlots();
        const ttl_ns: u64 = 30 * std.time.ns_per_s;
        const now = platform.epochNanos();
        var reaped: usize = 0;
        var index: u32 = 0;
        while (index < self.max_subscribers) : (index += 1) {
            const slot = &slots[index];
            const state = slot.state.load(.acquire);
            if (state != abi.subscriber_active and state != abi.subscriber_claiming) continue;
            const pid = slot.pid;
            const alive = pid == 0 or platform.processAlive(pid);
            const last = slot.last_seen_ns.load(.acquire);
            const stale = state == abi.subscriber_claiming or
                (last != 0 and now > last and now - last > ttl_ns);
            if (alive and !stale) continue;
            var ring = self.ringForSlot(index);
            while (ring.tryPop()) |entry| {
                if (entry.kind != .inline_payload) self.arena.release(entry.handle) catch {};
            }
            if (slot.state.cmpxchgWeak(state, abi.subscriber_free, .acq_rel, .acquire) == null) {
                slot.generation.store(slot.generation.load(.monotonic) +% 1, .release);
                slot.pid = 0;
                _ = self.header.subscriber_count.fetchSub(1, .acq_rel);
                reaped += 1;
            }
        }
        return reaped;
    }

    pub fn markStale(self: *Topic) void {
        self.segment.markStale();
    }

    /// Reset a crashed topic's queue and arena. Refuses when the owner is alive
    /// unless `force` is set.
    pub fn reclaim(self: *Topic, force: bool) segment_mod.Error!void {
        try self.segment.reclaim(force);
    }

    /// Reclaim this topic when its owner process died. Returns true when the
    /// segment was reset. Safe to call from a monitoring loop or CLI.
    pub fn reclaimIfStale(self: *Topic) bool {
        if (!self.segment.isStale()) return false;
        self.segment.reclaim(false) catch return false;
        return true;
    }

    fn fanoutQueued(self: *const Topic) u64 {
        const slots = self.segment.subscriberSlots();
        var total: u64 = 0;
        var index: u32 = 0;
        while (index < self.max_subscribers) : (index += 1) {
            const slot = &slots[index];
            if (slot.state.load(.acquire) != abi.subscriber_active) continue;
            const head = slot.ring_head.load(.acquire);
            const tail = slot.ring_tail.load(.acquire);
            total +%= head -% tail;
        }
        return total;
    }

    pub fn stats(self: *const Topic) Stats {
        const header = self.header;
        const stats_enabled = header.flags & abi.Flags.no_stats == 0;
        const free_blocks = if (stats_enabled) header.free_count.load(.acquire) else 0;
        return .{
            .segment_id = header.segment_id,
            .segment_generation = header.generation,
            .block_count = header.block_count,
            .block_size = header.block_size,
            .free_blocks = free_blocks,
            .outstanding_blocks = if (stats_enabled) header.block_count - free_blocks else 0,
            .published_total = if (stats_enabled) header.published_count.load(.acquire) else 0,
            .dropped_total = header.dropped_count.load(.acquire),
            .queued = if (self.direct)
                @intFromBool(self.arena.directQueued())
            else if (self.fanout)
                self.fanoutQueued()
            else
                self.ring.len(),
            .ring_capacity = header.ring_capacity,
        };
    }

    /// Refresh the liveliness timestamp for `manual_by_topic` style policies.
    pub fn heartbeat(self: *Topic) void {
        self.header.liveliness_ns.store(platform.epochNanos(), .release);
    }

    pub fn livelinessAlive(self: *const Topic, lease_ns: u64) bool {
        const last = self.header.liveliness_ns.load(.acquire);
        if (last == 0) return false;
        const now = platform.epochNanos();
        return now >= last and now - last <= lease_ns;
    }

    /// Report whether the configured liveliness lease has elapsed. Returns
    /// false when no lease is configured. `automatic` liveliness is refreshed
    /// on every publish; `manual_by_topic`/`manual_by_node` require `heartbeat`.
    pub fn livelinessExpired(self: *const Topic) bool {
        const lease = self.qos.liveliness_lease_ns orelse return false;
        return !self.livelinessAlive(lease);
    }

    /// Pollable local wakeup fd, when this topic was created in-process.
    /// Attached topics return null and use the shared futex word instead.
    pub fn wakeFd(self: *const Topic) ?std.posix.fd_t {
        if (self.wake_event) |event| return event.fd;
        return null;
    }

    /// Current futex wake sequence. It advances only when a remote futex
    /// waiter is registered; use `Subscriber.takeBlocking` for queue waits.
    /// Exposed for diagnostics and direct futex integration.
    pub fn wakeSequence(self: *const Topic) u32 {
        return self.header.wake_seq.load(.acquire);
    }

    /// Wait for a publish notification. Prefer `Subscriber.takeBlocking`,
    /// which registers before checking the queue and therefore cannot miss a
    /// publish. Direct callers must ensure a publish cannot land between their
    /// `take()` and this call.
    pub fn waitEvent(self: *Topic, timeout_ns: ?u64) Error!bool {
        if (self.wake_event != null) {
            const header = self.header;
            _ = header.waiters.fetchAdd(abi.local_waiter_increment, .acq_rel);
            defer _ = header.waiters.fetchSub(abi.local_waiter_increment, .acq_rel);
            return self.waitEventRegistered(timeout_ns);
        }
        const observed = self.wakeSequence();
        self.waitForWake(observed, timeout_ns);
        return self.wakeSequence() != observed;
    }

    fn waitEventRegistered(self: *Topic, timeout_ns: ?u64) Error!bool {
        if (self.wake_event) |*event| {
            if (!try event.waitReadable(timeout_ns)) return false;
            event.drain() catch {};
            return true;
        }
        return false;
    }

    /// Block until `wake_seq` changes or `timeout_ns` expires. Registers as a
    /// remote waiter for direct callers.
    fn waitForWake(self: *const Topic, observed: u32, timeout_ns: ?u64) void {
        _ = self.header.waiters.fetchAdd(abi.remote_waiter_increment, .acq_rel);
        defer _ = self.header.waiters.fetchSub(abi.remote_waiter_increment, .acq_rel);
        self.waitForWakeRegistered(observed, timeout_ns);
    }

    fn waitForWakeRegistered(self: *const Topic, observed: u32, timeout_ns: ?u64) void {
        if (builtin.os.tag != .linux) {
            platform.sleepNanos(timeout_ns orelse 100_000);
            return;
        }
        var timeout: std.os.linux.timespec = undefined;
        var timeout_ptr: u64 = 0;
        if (timeout_ns) |nanoseconds| {
            timeout = .{
                .sec = @intCast(nanoseconds / 1_000_000_000),
                .nsec = @intCast(nanoseconds % 1_000_000_000),
            };
            timeout_ptr = @intFromPtr(&timeout);
        }
        _ = std.os.linux.syscall6(
            std.os.linux.SYS.futex,
            @intFromPtr(&self.header.wake_seq.raw),
            @as(u64, @intFromEnum(std.os.linux.FUTEX_COMMAND.WAIT)),
            observed,
            timeout_ptr,
            0,
            0,
        );
    }

    fn wakeSubscribers(self: *Topic) void {
        const header = self.header;
        const shared = self.isShared();

        const waiters = header.waiters.load(.acquire);
        const local_waiters = waiters & abi.local_waiter_mask;

        // Fast path: no blocked subscribers, so no syscall and no need to
        // touch the shared flag.
        if (waiters == 0) return;

        // Non-shared topics only have local waiters; the eventfd is enough.
        if (!shared) {
            if (local_waiters > 0) {
                if (self.wake_event) |*event| event.signal() catch {};
            }
            return;
        }

        // Shared topics must use the futex because a remote publisher cannot
        // signal this process's eventfd. A local waiter may still be on the
        // eventfd if it registered before the topic was marked shared; signal
        // both paths for that transition.
        if (local_waiters > 0) {
            if (self.wake_event) |*event| event.signal() catch {};
        }
        if (self.ring.spsc) {
            const sequence = header.wake_seq.load(.monotonic);
            header.wake_seq.store(sequence +% 1, .release);
        } else {
            _ = header.wake_seq.fetchAdd(1, .release);
        }
        if (builtin.os.tag != .linux) return;
        _ = std.os.linux.syscall6(
            std.os.linux.SYS.futex,
            @intFromPtr(&header.wake_seq.raw),
            @as(u64, @intFromEnum(std.os.linux.FUTEX_COMMAND.WAKE)),
            std.math.maxInt(u32),
            0,
            0,
            0,
        );
    }

    /// Deadline is advisory: it reports whether the configured interval since
    /// the last publish has been exceeded.
    pub fn deadlineMissed(self: *const Topic, now_ns: u64) bool {
        const deadline = self.qos.deadline_ns orelse return false;
        const last = self.header.last_publish_ns.load(.acquire);
        if (last == 0) return false;
        return now_ns > last and now_ns - last > deadline;
    }

    pub fn latchedHandle(self: *const Topic) ?abi.MessageHandle {
        const header = self.header;
        const offset = header.latched_offset.load(.acquire);
        if (offset == 0) return null;
        return .{
            .segment_id = header.segment_id,
            .generation = header.latched_generation.load(.acquire),
            .offset = offset,
            .length = header.latched_length.load(.acquire),
        };
    }

    /// Take the transient-local latched sample. The caller owns the returned
    /// reference and must call `release`.
    pub fn takeLatched(self: *Topic) Error!?Received {
        const handle = self.latchedHandle() orelse return null;
        const block = self.arena.validate(handle) catch return null;
        if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.published)) return null;
        self.arena.retain(handle) catch return null;
        return .{
            .topic = self,
            .handle = handle,
            .payload = self.arena.payloadAtConst(handle.offset, handle.length),
            .kind = .data,
            .flags = 0,
            .timestamp_ns = self.header.last_publish_ns.load(.acquire),
        };
    }

    /// Release the transient-local latch and clear it.
    pub fn clearLatch(self: *Topic) void {
        const header = self.header;
        while (header.latch_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        defer header.latch_lock.store(0, .release);

        const old = abi.MessageHandle{
            .segment_id = header.segment_id,
            .generation = header.latched_generation.load(.acquire),
            .offset = header.latched_offset.load(.acquire),
            .length = header.latched_length.load(.acquire),
        };
        header.latched_offset.store(0, .release);
        header.latched_generation.store(0, .release);
        header.latched_length.store(0, .release);
        if (old.offset != 0) self.arena.release(old) catch {};
    }

    fn needsTimestamp(self: *const Topic) bool {
        return qosNeedsTimestamp(self.qos);
    }

    fn notePublished(self: *Topic, handle: ?abi.MessageHandle, timestamp_ns: u64) void {
        if (timestamp_ns != 0) {
            self.header.last_publish_ns.store(timestamp_ns, .release);
            if (self.qos.liveliness == .automatic) {
                self.header.liveliness_ns.store(timestamp_ns, .release);
            }
        }
        if (handle) |h| {
            if (self.qos.durability == .transient_local) self.latch(h);
        }
        self.wakeSubscribers();
    }

    fn releaseEntry(self: *Topic, entry: *const RingEntry) void {
        if (entry.kind == .inline_payload) return;
        self.arena.release(entry.handle) catch {};
    }

    fn latch(self: *Topic, handle: abi.MessageHandle) void {
        const header = self.header;
        while (header.latch_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        defer header.latch_lock.store(0, .release);

        self.arena.retain(handle) catch return;

        const old = abi.MessageHandle{
            .segment_id = header.segment_id,
            .generation = header.latched_generation.load(.acquire),
            .offset = header.latched_offset.load(.acquire),
            .length = header.latched_length.load(.acquire),
        };

        header.latched_offset.store(handle.offset, .release);
        header.latched_generation.store(handle.generation, .release);
        header.latched_length.store(@truncate(handle.length), .release);

        if (old.offset != 0 and !old.eql(handle)) {
            self.arena.release(old) catch {};
        }
    }
};

pub const Publisher = struct {
    topic: *Topic,
    /// Cached consumer tail for the cached-index SPSC ring. A stale value is
    /// safe: it can only make the producer believe there is less free space
    /// than there really is.
    tail_cache: u64 = 0,
    cache_generation: u64 = 0,
    cache_valid: bool = false,
    /// Active fan-out subscriber slots, refreshed when the shared
    /// `subscriber_count` word changes.
    slot_snapshot: [abi.max_fanout_subscribers]u32 = undefined,
    slot_snapshot_count: u32 = 0,
    slot_snapshot_word: u32 = 0,
    /// Per-slot consumer-tail cache for compact fan-out rings. Invalidated
    /// whenever the subscriber snapshot changes.
    fanout_tail_cache: [abi.max_fanout_subscribers]u64 = [_]u64{0} ** abi.max_fanout_subscribers,
    fanout_cache_valid: [abi.max_fanout_subscribers]bool = [_]bool{false} ** abi.max_fanout_subscribers,
    /// Ring views for the current snapshot, in snapshot order. The head/tail
    /// pointers are stable for a subscriber slot, so they only need rebuilding
    /// when the snapshot changes.
    fanout_rings: [abi.max_fanout_subscribers]Ring = undefined,

    fn refreshCache(self: *Publisher) void {
        const header = self.topic.header;
        self.tail_cache = header.ring_tail.load(.acquire);
        self.cache_generation = header.generation;
        self.cache_valid = true;
    }

    fn ensureCache(self: *Publisher) void {
        const header = self.topic.header;
        if (!self.cache_valid or self.cache_generation != header.generation) {
            self.refreshCache();
        }
    }

    fn pushEntryCached(self: *Publisher, entry: *const RingEntry) Error!void {
        const header = self.topic.header;
        const ring = &self.topic.ring;
        self.ensureCache();
        const capacity = ring.logicalCapacity();
        const pos = header.ring_head.load(.monotonic);
        if (pos -% self.tail_cache >= capacity) {
            self.tail_cache = header.ring_tail.load(.acquire);
            if (pos -% self.tail_cache >= capacity) return error.Full;
        }
        ring.writeEntryAt(pos, entry);
        header.ring_head.store(pos + 1, .release);
    }

    fn pushBlockBatchCached(self: *Publisher, loans: []const Loan, timestamp_ns: u64) usize {
        if (loans.len == 0) return 0;
        const header = self.topic.header;
        const ring = &self.topic.ring;
        self.ensureCache();
        const capacity = ring.logicalCapacity();
        const pos = header.ring_head.load(.monotonic);
        var free = capacity -% (pos -% self.tail_cache);
        if (free < loans.len) {
            self.tail_cache = header.ring_tail.load(.acquire);
            free = capacity -% (pos -% self.tail_cache);
        }
        const count = @min(loans.len, free);
        if (ring.compact) {
            var index: usize = 0;
            while (index < count) : (index += 1) {
                ring.writeCompactHandle(pos + index, loans[index].handle);
            }
        } else {
            const write_timestamp = self.topic.needsTimestamp();
            var index: usize = 0;
            while (index < count) : (index += 1) {
                const slot = &ring.slots[(pos + index) & ring.mask];
                if (write_timestamp) slot.timestamp_ns = timestamp_ns;
                slot.payload.handle = loans[index].handle;
            }
        }
        if (count > 0) header.ring_head.store(pos + count, .release);
        return count;
    }

    fn pushEntry(self: *Publisher, entry: *const RingEntry) Error!void {
        if (self.topic.cached_ring) return self.pushEntryCached(entry);
        return self.topic.ring.tryPush(entry);
    }

    fn refreshSlotSnapshot(self: *Publisher) void {
        const topic = self.topic;
        const slots = topic.segment.subscriberSlots();
        var count: u32 = 0;
        var index: u32 = 0;
        while (index < topic.max_subscribers) : (index += 1) {
            if (slots[index].state.load(.acquire) == abi.subscriber_active) {
                self.slot_snapshot[count] = index;
                count += 1;
            }
        }
        self.slot_snapshot_count = count;
        self.slot_snapshot_word = topic.header.subscriber_count.load(.acquire);
        @memset(self.fanout_cache_valid[0..], false);
        var ring_index: u32 = 0;
        while (ring_index < count) : (ring_index += 1) {
            self.fanout_rings[ring_index] = topic.ringForSlot(self.slot_snapshot[ring_index]);
        }
    }

    /// Push one handle into a compact fan-out ring without a per-slot
    /// sequence word. Returns false when the subscriber ring is full.
    fn pushFanoutCompact(self: *Publisher, slot_index: u32, ring_in: Ring, handle: abi.MessageHandle) bool {
        var ring = ring_in;
        const capacity = ring.logicalCapacity();
        const pos = ring.head.load(.monotonic);
        if (!self.fanout_cache_valid[slot_index]) {
            self.fanout_tail_cache[slot_index] = ring.tail.load(.acquire);
            self.fanout_cache_valid[slot_index] = true;
        }
        if (pos -% self.fanout_tail_cache[slot_index] >= capacity) {
            self.fanout_tail_cache[slot_index] = ring.tail.load(.acquire);
            if (pos -% self.fanout_tail_cache[slot_index] >= capacity) return false;
        }
        ring.writeCompactHandle(pos, handle);
        ring.head.store(pos + 1, .release);
        return true;
    }

    fn recordHistory(self: *Publisher, handle: abi.MessageHandle) void {
        const topic = self.topic;
        const depth = topic.header.history_depth;
        if (depth == 0) return;
        topic.arena.retain(handle) catch return;
        const entries = topic.segment.historyEntries();
        const pos = topic.header.history_head.fetchAdd(1, .acq_rel);
        const slot = &entries[pos & (depth - 1)];
        const old = slot.*;
        slot.* = handle;
        if (pos >= depth and !old.isZero()) topic.arena.release(old) catch {};
        const count = @min(pos + 1, depth);
        topic.header.history_count.store(count, .release);
    }

    /// Validate the prefix of a fan-out batch before any block is mutated.
    /// Loans that carry a block pointer skip the handle check, mirroring the
    /// per-loan publish path; loans without one are validated against the
    /// segment and get the resolved block cached.
    fn validateFanoutBatch(self: *Publisher, loans: []Loan, count: usize) Error!void {
        const topic = self.topic;
        const capacity = topic.arena.payloadCapacity();
        var index: usize = 0;
        while (index < count) : (index += 1) {
            const pending = &loans[index];
            if (pending.state != .loaned) return error.InvalidState;
            if (pending.handle.length > capacity) return error.PayloadTooLarge;
            const block = if (pending.block) |block| block else topic.arena.validate(pending.handle) catch return error.InvalidState;
            if (topic.arena.check_state and
                block.state.load(.acquire) != @intFromEnum(abi.BlockState.loaned))
            {
                return error.InvalidState;
            }
            pending.block = block;
        }
    }

    /// Deliver a batch of loans to every active subscriber compact ring with
    /// one head store per subscriber. Falls back to the per-loan path when a
    /// slot is not stable or the ring is not compact.
    fn publishFanoutBatch(
        self: *Publisher,
        loans: []Loan,
        timestamp_ns: u64,
        comptime trusted: bool,
    ) Error!usize {
        if (loans.len == 0) return 0;
        const topic = self.topic;
        const header = topic.header;
        if (header.subscriber_count.load(.acquire) != self.slot_snapshot_word) {
            self.refreshSlotSnapshot();
        }
        if (self.slot_snapshot_count == 0) {
            if (comptime !trusted) try self.validateFanoutBatch(loans, loans.len);
            for (loans) |*pending| {
                topic.arena.release(pending.handle) catch {};
                pending.state = .dropped;
            }
            _ = header.dropped_count.fetchAdd(loans.len, .acq_rel);
            return loans.len;
        }

        const active = self.slot_snapshot_count;
        // The batch path assumes every snapshot slot is still active; a
        // membership change falls back to the per-loan path.
        for (self.slot_snapshot[0..active]) |slot_index| {
            if (topic.segment.subscriberSlots()[slot_index].state.load(.acquire) != abi.subscriber_active) {
                return error.InvalidState;
            }
        }

        var max_count: usize = @min(loans.len, max_batch);
        for (self.slot_snapshot[0..active], 0..) |slot_index, position| {
            var ring = self.fanout_rings[position];
            const capacity = ring.logicalCapacity();
            const pos = ring.head.load(.monotonic);
            if (!self.fanout_cache_valid[slot_index]) {
                self.fanout_tail_cache[slot_index] = ring.tail.load(.acquire);
                self.fanout_cache_valid[slot_index] = true;
            }
            if (pos -% self.fanout_tail_cache[slot_index] >= capacity) {
                self.fanout_tail_cache[slot_index] = ring.tail.load(.acquire);
            }
            const used = pos -% self.fanout_tail_cache[slot_index];
            if (used >= capacity) {
                max_count = 0;
                break;
            }
            max_count = @min(max_count, @as(usize, @intCast(capacity - used)));
        }
        if (max_count == 0) return 0;

        // The non-trusted entry point accepts arbitrary loans, so validate
        // the prefix before the first block state mutation. A failure falls
        // back to the per-loan path, which reproduces the exact per-sample
        // outcome (including a partially published prefix).
        if (comptime !trusted) try self.validateFanoutBatch(loans, max_count);

        // Mark each block published and reserve one reference per subscriber.
        // The loan exclusively owns the block until the ring head stores
        // below, so the publisher can set the reference count directly instead
        // of a locked read-modify-write per sample.
        var reserved: usize = 0;
        while (reserved < max_count) : (reserved += 1) {
            const block = loans[reserved].block orelse return error.InvalidState;
            topic.arena.markPublishedAssumeLoaned(block, loans[reserved].handle);
            if (active > 1) block.refcount.store(@intCast(active), .release);
        }

        for (self.slot_snapshot[0..active], 0..) |_, position| {
            var ring = self.fanout_rings[position];
            const pos = ring.head.load(.monotonic);
            var index: usize = 0;
            while (index < max_count) : (index += 1) {
                ring.writeCompactHandle(pos + index, loans[index].handle);
            }
            ring.head.store(pos + max_count, .release);
        }

        var index: usize = 0;
        while (index < max_count) : (index += 1) {
            loans[index].state = .published;
            if (header.history_depth != 0) self.recordHistory(loans[index].handle);
        }
        topic.notePublished(loans[0].handle, timestamp_ns);
        return max_count;
    }

    /// Deliver one entry to every active subscriber ring. Each queue owns one
    /// block reference; the loan reference is released at the end. A slow
    /// subscriber is handled by its own overflow policy and never blocks the
    /// others.
    fn publishFanout(self: *Publisher, sample: ?*Loan, entry: *const RingEntry) Error!PublishResult {
        const topic = self.topic;
        const header = topic.header;
        if (header.subscriber_count.load(.acquire) != self.slot_snapshot_word) {
            self.refreshSlotSnapshot();
        }

        const is_block = entry.kind != .inline_payload;
        // Count active subscribers and identify the last one. The last
        // subscriber uses the loan reference; the others get pre-retained
        // references before any sample becomes visible, so a fast subscriber
        // cannot free the block while delivery is still in progress.
        var active_count: usize = 0;
        var last_active: usize = 0;
        for (self.slot_snapshot[0..self.slot_snapshot_count], 0..) |slot_index, position| {
            if (topic.segment.subscriberSlots()[slot_index].state.load(.acquire) == abi.subscriber_active) {
                active_count += 1;
                last_active = position;
            }
        }
        var prepaid: usize = 0;
        var loan_ref_owned = is_block;
        if (is_block and active_count > 1) {
            prepaid = active_count - 1;
            // The published block is still exclusively owned by this loan, so
            // its subscriber reference count can be set directly instead of a
            // locked read-modify-write.
            if (sample) |pending| {
                if (pending.block) |block| {
                    block.refcount.store(@intCast(active_count), .release);
                } else {
                    topic.arena.retainMany(entry.handle, @intCast(prepaid)) catch return error.InvalidState;
                }
            } else {
                topic.arena.retainMany(entry.handle, @intCast(prepaid)) catch return error.InvalidState;
            }
        }

        var delivered: usize = 0;
        var dropped: usize = 0;
        for (self.slot_snapshot[0..self.slot_snapshot_count], 0..) |slot_index, position| {
            const slot = &topic.segment.subscriberSlots()[slot_index];
            if (slot.state.load(.acquire) != abi.subscriber_active) continue;
            var ring = self.fanout_rings[position];

            if (!is_block) {
                ring.tryPush(entry) catch {
                    dropped += 1;
                    continue;
                };
                delivered += 1;
                continue;
            }

            const use_loan_ref = position == last_active;
            if (!use_loan_ref) {
                if (prepaid == 0) {
                    dropped += 1;
                    continue;
                }
                prepaid -= 1;
            }

            if (topic.compact_ring) {
                if (self.pushFanoutCompact(slot_index, ring, entry.handle)) {
                    if (use_loan_ref) loan_ref_owned = false;
                    delivered += 1;
                    continue;
                }
                if (!use_loan_ref) topic.arena.release(entry.handle) catch {};
                dropped += 1;
                continue;
            }
            ring.tryPush(entry) catch {
                if (!use_loan_ref) topic.arena.release(entry.handle) catch {};
                const policy: qos_mod.OverflowPolicy = @enumFromInt(slot.overflow);
                if (policy == .drop_oldest) {
                    if (ring.tryPop()) |old| {
                        if (old.kind != .inline_payload) topic.arena.release(old.handle) catch {};
                        if (!use_loan_ref) {
                            topic.arena.retain(entry.handle) catch {
                                dropped += 1;
                                continue;
                            };
                        }
                        ring.tryPush(entry) catch {
                            if (!use_loan_ref) topic.arena.release(entry.handle) catch {};
                            dropped += 1;
                            continue;
                        };
                        if (use_loan_ref) loan_ref_owned = false;
                        delivered += 1;
                        continue;
                    }
                }
                dropped += 1;
                continue;
            };
            if (use_loan_ref) loan_ref_owned = false;
            delivered += 1;
        }

        // Release unused pre-retained references (slots that went inactive)
        // and the loan reference if no subscriber took it.
        while (prepaid > 0) : (prepaid -= 1) topic.arena.release(entry.handle) catch {};
        if (is_block) {
            // Record history before dropping the loan reference: the history
            // slot keeps its own reference.
            if (self.slot_snapshot_count == 0 or delivered > 0) {
                self.recordHistory(entry.handle);
            }
            if (loan_ref_owned) topic.arena.release(entry.handle) catch {};
        }
        if (sample) |pending| {
            pending.state = if (delivered > 0 or self.slot_snapshot_count == 0) .published else .dropped;
        }
        if (dropped > 0 or self.slot_snapshot_count == 0) {
            _ = header.dropped_count.fetchAdd(@max(dropped, 1), .acq_rel);
        }
        if (delivered > 0) {
            topic.notePublished(if (sample) |pending| pending.handle else null, entry.timestamp_ns);
            return .published;
        }
        if (self.slot_snapshot_count == 0) return .published;
        return .dropped_newest;
    }

    pub fn loan(self: *Publisher) Error!Loan {
        const allocation = if (self.topic.direct)
            try self.topic.arena.allocDirect()
        else
            try self.topic.arena.alloc();
        return .{
            .topic = self.topic,
            .handle = allocation.handle,
            .payload = allocation.payload,
            .block = allocation.block,
        };
    }

    pub fn cancel(self: *Publisher, sample: *Loan) void {
        if (sample.state != .loaned) return;
        if (self.topic.direct) {
            if (sample.block) |block| {
                self.topic.arena.cancelDirect(block);
            } else {
                self.topic.arena.cancel(sample.handle) catch {};
            }
        } else {
            self.topic.arena.cancel(sample.handle) catch {};
        }
        sample.state = .cancelled;
    }

    /// Publish a loan. On `would_block` the loan remains valid and the caller
    /// must retry or cancel it.
    pub fn publish(self: *Publisher, sample: *Loan) Error!PublishResult {
        if (sample.state != .loaned) return error.InvalidState;
        if (sample.handle.length > self.topic.arena.payloadCapacity()) return error.PayloadTooLarge;

        const timestamp_ns: u64 = if (self.topic.needsTimestamp()) platform.monotonicNanos() else 0;

        // Direct handoff: the block is the queue, so there is no ring push and
        // no overflow outcome.
        if (self.topic.direct) {
            const block = sample.block orelse return error.InvalidState;
            if (builtin.mode == .Debug) {
                std.debug.assert(block == self.topic.arena.directBlock());
                std.debug.assert(sample.handle.offset == self.topic.header.data_offset);
                std.debug.assert(@as(u32, @truncate(block.generation.load(.monotonic))) ==
                    sample.handle.generation);
            }
            self.topic.arena.publishDirect(block, sample.handle);
            sample.state = .published;
            self.topic.notePublished(sample.handle, timestamp_ns);
            return .published;
        }

        const block = sample.block orelse try self.topic.arena.validate(sample.handle);
        if (builtin.mode == .Debug) {
            const checked: ?*abi.BlockHeader = self.topic.arena.validate(sample.handle) catch null;
            std.debug.assert(checked == block);
        }
        if (self.topic.arena.check_state and
            block.state.load(.acquire) != @intFromEnum(abi.BlockState.loaned)) return error.InvalidState;
        self.topic.arena.markPublishedAssumeLoaned(block, sample.handle);

        var entry = RingEntry{
            .handle = sample.handle,
            .kind = .data,
            .flags = 0,
            .timestamp_ns = timestamp_ns,
            .inline_bytes = undefined,
        };
        return self.enqueue(sample, &entry);
    }

    /// Allocate up to `out.len` loans with one free-list pop.
    pub fn loanBatch(self: *Publisher, out: []Loan) usize {
        return self.topic.arena.allocBatchLoans(self.topic, LoanState.loaned, out, 0);
    }

    /// Allocate up to `out.len` loans with a common payload length. The
    /// length is written into the handle during allocation, so the caller can
    /// skip a per-loan `setLength` call.
    pub fn loanBatchSized(self: *Publisher, out: []Loan, length: u64) Error!usize {
        if (length > self.topic.arena.payloadCapacity()) return error.PayloadTooLarge;
        return self.topic.arena.allocBatchLoans(self.topic, LoanState.loaned, out, length);
    }

    /// Publish a batch of loans. This fast path is limited to `keep_all` +
    /// `block` + non-transient-local topics; other configurations fall back to
    /// per-loan publishing. Compact fan-out topics also batch when they are
    /// not transient-local.
    pub fn publishBatch(self: *Publisher, loans: []Loan) Error!usize {
        return self.publishBatchInner(loans, false);
    }

    /// Trusted fast path for loans that came from this publisher's
    /// `loanBatch`/`loanBatchSized` and were not mutated. It skips the per-loan
    /// state/length validation on the flat fast path and on the compact
    /// fan-out batch path; other configurations fall back to `publishBatch`.
    pub fn publishBatchTrusted(self: *Publisher, loans: []Loan) Error!usize {
        if (self.topic.fanout) {
            if (self.topic.compact_ring) {
                return self.publishBatchInner(loans, true);
            }
            return self.publishBatchInner(loans, false);
        }
        if (self.topic.direct or
            !self.topic.arena.flat or
            self.topic.header.flags & abi.Flags.no_stats == 0)
        {
            return self.publishBatchInner(loans, false);
        }
        return self.publishBatchInner(loans, true);
    }

    fn publishBatchInner(self: *Publisher, loans: []Loan, comptime trusted: bool) Error!usize {
        if (loans.len == 0) return 0;

        // Fan-out pushes each sample into every subscriber ring. Compact
        // per-subscriber rings can push a whole batch with one head store per
        // subscriber; other configurations fall back to per-loan publish.
        // Transient-local topics keep the per-loan path because every sample
        // needs its own latched reference.
        if (self.topic.fanout) {
            if (self.topic.compact_ring and
                self.topic.qos.durability != .transient_local and
                loans.len > 1)
            {
                const timestamp_ns: u64 = if (self.topic.needsTimestamp()) platform.monotonicNanos() else 0;
                if (self.publishFanoutBatch(loans, timestamp_ns, trusted)) |pushed| {
                    return pushed;
                } else |err| switch (err) {
                    // Membership changed or a non-trusted loan failed
                    // validation; fall back to the per-loan path for exact
                    // per-sample semantics.
                    error.InvalidState, error.PayloadTooLarge => {},
                    else => return err,
                }
            }
            var published: usize = 0;
            for (loans) |*pending| {
                const result = self.publish(pending) catch |err| {
                    if (published == 0) return err;
                    break;
                };
                if (result != .published) break;
                published += 1;
            }
            return published;
        }

        // A direct topic has one block, so a batch can only publish one loan.
        if (self.topic.direct) {
            const result = try self.publish(&loans[0]);
            return if (result == .published) 1 else 0;
        }

        if (self.topic.qos.history != .keep_all or
            self.topic.qos.overflow != .block or
            self.topic.qos.durability == .transient_local)
        {
            var published: usize = 0;
            for (loans) |*pending| {
                const result = try self.publish(pending);
                if (result != .published) break;
                published += 1;
            }
            return published;
        }

        const limit = @min(loans.len, max_batch);
        // Loans are always block-backed, so the compact block-only ring push
        // is valid even when the topic also supports inline messages. Slots
        // previously used by an inline sample must have their metadata
        // cleared so the consumer does not misread the block as inline.
        const clear_metadata = self.topic.inline_max_bytes != 0;
        const flat = self.topic.arena.flat;
        const cached_ring = self.topic.cached_ring;
        const no_stats = self.topic.header.flags & abi.Flags.no_stats != 0;
        const payload_capacity = self.topic.arena.payloadCapacity();
        var handles: [max_batch]abi.MessageHandle = undefined;
        var prepared: usize = 0;
        const timestamp_ns: u64 = if (self.topic.needsTimestamp()) platform.monotonicNanos() else 0;

        while (prepared < limit) : (prepared += 1) {
            const pending = &loans[prepared];
            if (comptime !trusted) {
                if (pending.state != .loaned) break;
                if (pending.handle.length > payload_capacity) {
                    self.revertPrepared(loans, prepared);
                    return error.PayloadTooLarge;
                }
                // Flat topics already own the loan and never write the block
                // header on publish; skip the validation/state/bookkeeping
                // pass when statistics are disabled.
                if (!flat or !no_stats) {
                    const block = pending.block orelse self.topic.arena.validate(pending.handle) catch |err| {
                        self.revertPrepared(loans, prepared);
                        return err;
                    };
                    if (self.topic.arena.check_state and
                        block.state.load(.acquire) != @intFromEnum(abi.BlockState.loaned))
                    {
                        self.revertPrepared(loans, prepared);
                        return error.InvalidState;
                    }
                    self.topic.arena.markPublishedAssumeLoaned(block, pending.handle);
                }
            }
            if (!cached_ring) handles[prepared] = pending.handle;
        }

        const pushed = if (cached_ring)
            self.pushBlockBatchCached(loans[0..prepared], timestamp_ns)
        else
            self.topic.ring.tryPushBlockBatch(
                handles[0..prepared],
                timestamp_ns,
                clear_metadata,
                self.topic.needsTimestamp(),
            );
        var index: usize = 0;
        while (index < prepared) : (index += 1) {
            if (index < pushed) {
                loans[index].state = .published;
            } else {
                self.topic.arena.revertPublished(loans[index].handle) catch {};
            }
        }
        if (pushed > 0) {
            self.topic.notePublished(loans[0].handle, timestamp_ns);
        }
        return pushed;
    }

    fn revertPrepared(self: *Publisher, loans: []Loan, count: usize) void {
        for (loans[0..count]) |*pending| {
            self.topic.arena.revertPublished(pending.handle) catch {};
            pending.state = .loaned;
        }
    }

    fn enqueue(self: *Publisher, sample: ?*Loan, entry: *const RingEntry) Error!PublishResult {
        if (self.topic.fanout) return self.publishFanout(sample, entry);
        // `keep_last` is a bounded history, independent of ring capacity.
        var evicted = false;
        if (self.topic.qos.history == .keep_last) {
            while (self.topic.ring.len() >= self.topic.qos.depth) {
                const old = self.topic.ring.tryPop() orelse break;
                self.topic.releaseEntry(&old);
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                evicted = true;
            }
        }

        // Best-effort publishers never block; degrade a `block` policy to
        // `drop_newest` when the ring is genuinely full.
        const policy: qos_mod.OverflowPolicy = if (self.topic.qos.reliability == .best_effort and
            self.topic.qos.overflow == .block) .drop_newest else self.topic.qos.overflow;

        switch (policy) {
            .block => {
                self.pushEntry(entry) catch |err| switch (err) {
                    error.Full => {
                        if (sample) |pending| try self.topic.arena.revertPublished(pending.handle);
                        return .would_block;
                    },
                    else => return err,
                };
                if (sample) |pending| pending.state = .published;
                self.topic.notePublished(if (sample) |pending| pending.handle else null, entry.timestamp_ns);
                return if (evicted) .dropped_oldest else .published;
            },
            .drop_newest => {
                self.pushEntry(entry) catch |err| switch (err) {
                    error.Full => {
                        if (sample) |pending| {
                            self.topic.arena.release(pending.handle) catch {};
                            pending.state = .dropped;
                        }
                        _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                        return .dropped_newest;
                    },
                    else => return err,
                };
                if (sample) |pending| pending.state = .published;
                self.topic.notePublished(if (sample) |pending| pending.handle else null, entry.timestamp_ns);
                return if (evicted) .dropped_oldest else .published;
            },
            .drop_oldest => {
                var dropped = evicted;
                var spin: usize = 0;
                while (true) : (spin += 1) {
                    self.pushEntry(entry) catch |err| switch (err) {
                        error.Full => {
                            if (self.topic.ring.tryPop()) |old| {
                                self.topic.releaseEntry(&old);
                                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                                dropped = true;
                                continue;
                            }
                            // A concurrent consumer drained the ring; retry the
                            // push a bounded number of times before giving up.
                            if (spin > 64) {
                                if (sample) |pending| try self.topic.arena.revertPublished(pending.handle);
                                return .would_block;
                            }
                            std.atomic.spinLoopHint();
                            continue;
                        },
                        else => return err,
                    };
                    if (sample) |pending| pending.state = .published;
                    self.topic.notePublished(if (sample) |pending| pending.handle else null, entry.timestamp_ns);
                    return if (dropped) .dropped_oldest else .published;
                }
            },
        }
    }

    /// Convenience helper for small payloads. Payloads within the topic's
    /// inline limit are stored directly in the ring slot; larger payloads are
    /// copied into a loan.
    pub fn publishSlice(self: *Publisher, bytes: []const u8) Error!PublishResult {
        if (!self.topic.direct and
            self.topic.inline_max_bytes > 0 and
            bytes.len <= self.topic.inline_max_bytes and
            self.topic.qos.durability != .transient_local)
        {
            var entry = RingEntry{
                .kind = .inline_payload,
                .flags = 0,
                .timestamp_ns = if (self.topic.needsTimestamp()) platform.monotonicNanos() else 0,
                .length = @intCast(bytes.len),
            };
            @memcpy(entry.inline_bytes[0..bytes.len], bytes);
            return self.enqueue(null, &entry);
        }

        var sample = try self.loan();
        if (bytes.len > sample.capacity()) {
            self.cancel(&sample);
            return error.PayloadTooLarge;
        }
        @memcpy(sample.payload[0..bytes.len], bytes);
        try sample.setLength(bytes.len);
        const result = self.publish(&sample) catch |err| {
            self.cancel(&sample);
            return err;
        };
        return result;
    }

    /// Publish up to `max_batch` inline payloads with one ring push. Stops at
    /// the first payload larger than the topic's inline limit (the caller can
    /// publish the rest through `publishSlice`). Returns the number of samples
    /// accepted; zero means the ring is full and the caller should retry.
    pub fn publishSliceBatch(self: *Publisher, payloads: []const []const u8) Error!usize {
        if (payloads.len == 0) return 0;

        if (self.topic.fanout) {
            var published: usize = 0;
            for (payloads) |payload| {
                const result = self.publishSlice(payload) catch |err| {
                    if (published == 0) return err;
                    break;
                };
                if (result != .published) break;
                published += 1;
            }
            return published;
        }

        // The batched path keeps the queue semantics of the per-sample inline
        // path; configurations with eviction or drop policies fall back so
        // their accounting stays exact.
        if (self.topic.direct or
            self.topic.inline_max_bytes == 0 or
            self.topic.qos.history != .keep_all or
            self.topic.qos.overflow != .block or
            self.topic.qos.reliability != .reliable or
            self.topic.qos.durability == .transient_local)
        {
            var published: usize = 0;
            for (payloads) |payload| {
                const result = try self.publishSlice(payload);
                if (result != .published) break;
                published += 1;
            }
            return published;
        }

        const limit = @min(payloads.len, max_batch);
        const timestamp_ns: u64 = if (self.topic.needsTimestamp()) platform.monotonicNanos() else 0;
        var entries: [max_batch]RingEntry = undefined;
        var prepared: usize = 0;
        while (prepared < limit) : (prepared += 1) {
            const payload = payloads[prepared];
            if (payload.len > self.topic.inline_max_bytes) break;
            entries[prepared] = .{
                .kind = .inline_payload,
                .flags = 0,
                .timestamp_ns = timestamp_ns,
                .length = @intCast(payload.len),
            };
            @memcpy(entries[prepared].inline_bytes[0..payload.len], payload);
        }
        if (prepared == 0) return 0;

        const pushed = self.topic.ring.tryPushBatch(entries[0..prepared]);
        if (pushed > 0) self.topic.notePublished(null, timestamp_ns);
        return pushed;
    }
};

pub const Subscriber = struct {
    topic: *Topic,
    /// Ring bound to this subscriber. The legacy path shares the topic ring;
    /// a fan-out subscriber owns its slot ring.
    ring: Ring,
    slot_index: u32 = 0,
    slot_generation: u32 = 0,
    fanout: bool = false,
    /// Periodic heartbeat counter for the fan-out TTL reaper.
    take_count: u32 = 0,
    /// Popped ring entries backing inline payloads. A batch can return up to
    /// `max_batch` inline samples, so each `Received.payload` points at a
    /// distinct entry and no second copy is needed. All inline payloads
    /// returned by one `take`/`takeBatch` call remain valid until the next
    /// call on this subscriber (or until the subscriber itself is moved).
    inline_entries: [max_batch]RingEntry = undefined,
    /// Cached producer head for the cached-index SPSC ring. A stale value can
    /// only make the consumer believe the queue is emptier than it is; it is
    /// refreshed when the cached window is exhausted.
    head_cache: u64 = 0,
    cache_generation: u64 = 0,
    cache_valid: bool = false,

    /// Release a fan-out slot and drain any queued samples. A legacy
    /// single-subscriber endpoint has no slot and does nothing.
    pub fn deinit(self: *Subscriber) void {
        if (!self.fanout) return;
        const slots = self.topic.segment.subscriberSlots();
        const slot = &slots[self.slot_index];
        while (self.ring.tryPop()) |entry| {
            if (entry.kind != .inline_payload) self.topic.arena.release(entry.handle) catch {};
        }
        if (slot.generation.load(.acquire) != self.slot_generation) return;
        if (slot.state.cmpxchgWeak(abi.subscriber_active, abi.subscriber_free, .acq_rel, .acquire) == null) {
            slot.generation.store(self.slot_generation +% 1, .release);
            slot.pid = 0;
            _ = self.topic.header.subscriber_count.fetchSub(1, .acq_rel);
        }
    }

    fn heartbeat(self: *Subscriber) void {
        if (!self.fanout) return;
        self.take_count +%= 1;
        if (self.take_count & 0x3ff != 0) return;
        const slot = &self.topic.segment.subscriberSlots()[self.slot_index];
        slot.last_seen_ns.store(platform.epochNanos(), .release);
    }

    fn refreshCache(self: *Subscriber) void {
        const header = self.topic.header;
        self.head_cache = self.ring.head.load(.acquire);
        self.cache_generation = if (self.fanout) self.slot_generation else header.generation;
        self.cache_valid = true;
    }

    fn ensureCache(self: *Subscriber) void {
        const generation = if (self.fanout) self.slot_generation else self.topic.header.generation;
        if (!self.cache_valid or self.cache_generation != generation) {
            self.refreshCache();
        }
    }

    fn popEntryCached(self: *Subscriber) ?RingEntry {
        const ring = &self.ring;
        self.ensureCache();
        const pos = self.ring.tail.load(.monotonic);
        if (self.head_cache -% pos == 0) {
            self.head_cache = self.ring.head.load(.acquire);
            if (self.head_cache -% pos == 0) return null;
        }
        const entry = ring.readEntryAt(pos);
        self.ring.tail.store(pos + 1, .release);
        return entry;
    }

    fn popBlockBatchCached(self: *Subscriber, handles: []abi.MessageHandle, timestamps: []u64) usize {
        const limit = @min(handles.len, timestamps.len);
        if (limit == 0) return 0;
        const ring = &self.ring;
        self.ensureCache();
        const pos = self.ring.tail.load(.monotonic);
        var available = self.head_cache -% pos;
        if (available == 0) {
            self.head_cache = self.ring.head.load(.acquire);
            available = self.head_cache -% pos;
        }
        const count: usize = @intCast(@min(@as(u64, @intCast(limit)), available));
        if (ring.compact) {
            var index: usize = 0;
            while (index < count) : (index += 1) {
                handles[index] = ring.readCompactHandle(pos + index);
            }
        } else {
            const read_timestamp = self.topic.needsTimestamp();
            var index: usize = 0;
            while (index < count) : (index += 1) {
                const slot = &ring.slots[(pos + index) & ring.mask];
                handles[index] = slot.payload.handle;
                if (read_timestamp) timestamps[index] = slot.timestamp_ns;
            }
        }
        if (count > 0) self.ring.tail.store(pos + count, .release);
        return count;
    }

    fn popEntry(self: *Subscriber) ?RingEntry {
        if (self.topic.cached_ring) return self.popEntryCached();
        return self.ring.tryPop();
    }

    /// Take the next valid sample. Samples older than the QoS lifespan are
    /// released and counted as dropped. Returns null when the queue is empty.
    pub fn take(self: *Subscriber) Error!?Received {
        self.heartbeat();
        if (self.topic.direct) return self.takeDirect();

        while (true) {
            const entry = self.popEntry() orelse return null;

            if (entry.kind == .inline_payload) {
                if (entry.length > abi.inline_payload_capacity) return error.NotPublished;
                self.inline_entries[0] = entry;
                return .{
                    .topic = self.topic,
                    .handle = .{},
                    .payload = self.inline_entries[0].inline_bytes[0..entry.length],
                    .kind = .inline_payload,
                    .flags = entry.flags,
                    .timestamp_ns = entry.timestamp_ns,
                };
            }

            const block = self.topic.arena.validate(entry.handle) catch |err| {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return err;
            };
            if (self.topic.arena.check_state and
                block.state.load(.acquire) != @intFromEnum(abi.BlockState.published))
            {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return error.NotPublished;
            }

            if (self.topic.qos.lifespan_ns) |lifespan| {
                const now = platform.monotonicNanos();
                if (now > entry.timestamp_ns and now - entry.timestamp_ns > lifespan) {
                    self.topic.releaseEntry(&entry);
                    _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                    continue;
                }
            }

            return .{
                .topic = self.topic,
                .handle = entry.handle,
                .payload = self.topic.arena.payloadAtConst(entry.handle.offset, entry.handle.length),
                .kind = entry.kind,
                .flags = entry.flags,
                // Batched block publishes skip the slot timestamp when no QoS
                // feature consumes it; report zero instead of stale data.
                .timestamp_ns = if (self.topic.needsTimestamp()) entry.timestamp_ns else 0,
                .block = block,
            };
        }
    }

    /// Direct single-block take. The block state is the queue: `published`
    /// means a sample is waiting, `taken` means the subscriber owns it and the
    /// producer cannot reuse the block until `release`.
    fn takeDirect(self: *Subscriber) ?Received {
        const topic = self.topic;
        const block = topic.arena.directBlock();
        if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.published)) return null;
        block.state.store(@intFromEnum(abi.BlockState.taken), .release);

        const generation = block.generation.load(.monotonic);
        const length = block.payload_len.load(.acquire);
        return .{
            .topic = topic,
            .handle = .{
                .segment_id = topic.header.segment_id,
                .generation = @truncate(generation),
                .offset = topic.header.data_offset,
                .length = length,
            },
            .payload = topic.arena.payloadAtConst(topic.header.data_offset, length),
            .kind = .data,
            .flags = 0,
            .timestamp_ns = 0,
            .block = block,
        };
    }

    /// Take up to `out.len` samples (capped at 128 per call). Block-only topics
    /// use a compact handle pop; compact rings without the multi-KiB prefetch
    /// path read each handle straight into `out` (no intermediate handle
    /// array). Inline-capable topics pop full entries so a batch can contain
    /// both inline and block samples. Inline payloads are copied into a ring of
    /// subscriber-owned buffers and stay valid until the next `take`/
    /// `takeBatch` call.
    pub fn takeBatch(self: *Subscriber, out: []Received) Error!usize {
        self.heartbeat();
        if (self.topic.direct) {
            if (out.len == 0) return 0;
            if (self.takeDirect()) |received| {
                out[0] = received;
                return 1;
            }
            return 0;
        }

        if (self.topic.inline_max_bytes == 0) {
            // Compact rings store block handles directly and never carry
            // timestamps; read them straight into `out` instead of building an
            // intermediate handle/timestamp array.
            if (self.topic.compact_ring and !self.topic.prefetch_block_headers) {
                return self.takeCompactBatch(out);
            }
            // MPMC block-only rings without timestamps or header prefetch can
            // also read slots straight into `out`.
            if (!self.ring.spsc and
                !self.topic.prefetch_block_headers and
                !self.topic.needsTimestamp())
            {
                return self.takeMpmcBatch(out);
            }
            var handles: [max_batch]abi.MessageHandle = undefined;
            var timestamps: [max_batch]u64 = undefined;
            const limit = @min(out.len, max_batch);
            const want_timestamp = self.topic.needsTimestamp();
            const check_state = self.topic.arena.check_state;
            const lifespan_ns = self.topic.qos.lifespan_ns;
            const popped = if (self.topic.cached_ring)
                self.popBlockBatchCached(handles[0..limit], timestamps[0..limit])
            else
                self.ring.tryPopBlockBatch(
                    handles[0..limit],
                    timestamps[0..limit],
                    want_timestamp,
                );

            // Block headers are one block-stride apart. Prefetching helps when
            // the stride defeats the hardware prefetcher (multi-KiB blocks)
            // but hurts small blocks, where the extra instruction is pure
            // overhead. The paths are separate functions so the small-block
            // loop keeps its own code layout.
            if (self.topic.prefetch_block_headers) {
                return self.takeBlockSamplesPrefetch(
                    handles[0..popped],
                    timestamps[0..],
                    popped,
                    want_timestamp,
                    check_state,
                    lifespan_ns,
                    4,
                    out,
                );
            }
            return self.takeBlockSamplesPlain(
                handles[0..popped],
                timestamps[0..],
                popped,
                want_timestamp,
                check_state,
                lifespan_ns,
                out,
            );
        }

        // Inline-capable topics can mix inline and block samples in one ring,
        // so pop full entries and convert both kinds. The entries stay in the
        // subscriber, so inline payloads need no second copy.
        const limit = @min(out.len, max_batch);
        const entries = self.inline_entries[0..limit];
        const check_state = self.topic.arena.check_state;
        const lifespan_ns = self.topic.qos.lifespan_ns;
        const popped = self.ring.tryPopBatch(entries);

        var count: usize = 0;
        for (entries[0..popped], 0..) |*entry, index| {
            if (entry.kind == .inline_payload) {
                if (entry.length > abi.inline_payload_capacity) return error.NotPublished;
                out[count] = .{
                    .topic = self.topic,
                    .handle = .{},
                    .payload = self.inline_entries[index].inline_bytes[0..entry.length],
                    .kind = .inline_payload,
                    .flags = entry.flags,
                    .timestamp_ns = entry.timestamp_ns,
                };
                count += 1;
                continue;
            }

            const block = self.topic.arena.validate(entry.handle) catch |err| {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return err;
            };
            if (check_state and
                block.state.load(.acquire) != @intFromEnum(abi.BlockState.published))
            {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return error.NotPublished;
            }

            if (lifespan_ns) |lifespan| {
                const now = platform.monotonicNanos();
                if (now > entry.timestamp_ns and now - entry.timestamp_ns > lifespan) {
                    self.topic.releaseEntry(entry);
                    _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                    continue;
                }
            }

            out[count] = .{
                .topic = self.topic,
                .handle = entry.handle,
                .payload = self.topic.arena.payloadAtConst(entry.handle.offset, entry.handle.length),
                .kind = entry.kind,
                .flags = entry.flags,
                .timestamp_ns = entry.timestamp_ns,
                .block = block,
            };
            count += 1;
        }
        return count;
    }

    /// Convert popped block handles into `Received` entries, prefetching the
    /// block header four samples ahead. Used for multi-KiB blocks, where the
    /// block stride defeats the hardware prefetcher.
    fn takeBlockSamplesPrefetch(
        self: *Subscriber,
        handles: []const abi.MessageHandle,
        timestamps: []const u64,
        popped: usize,
        want_timestamp: bool,
        check_state: bool,
        lifespan_ns: ?u64,
        comptime distance: usize,
        out: []Received,
    ) Error!usize {
        var count: usize = 0;
        for (0..popped) |index| {
            const handle = handles[index];
            if (index + distance < popped) {
                const ahead = handles[index + distance];
                if (ahead.offset < self.topic.segment.memory.len) {
                    @prefetch(self.topic.segment.memory.ptr + ahead.offset, .{});
                }
            }
            const block = self.topic.arena.validate(handle) catch |err| {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return err;
            };
            if (check_state and
                block.state.load(.acquire) != @intFromEnum(abi.BlockState.published))
            {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return error.NotPublished;
            }

            const timestamp_ns = if (want_timestamp) timestamps[index] else 0;

            if (lifespan_ns) |lifespan| {
                const now = platform.monotonicNanos();
                if (now > timestamp_ns and now - timestamp_ns > lifespan) {
                    self.topic.arena.release(handle) catch {};
                    _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                    continue;
                }
            }

            out[count] = .{
                .topic = self.topic,
                .handle = handle,
                .payload = self.topic.arena.payloadAtConst(handle.offset, handle.length),
                .kind = .data,
                .flags = 0,
                .timestamp_ns = timestamp_ns,
                .block = block,
            };
            count += 1;
        }
        return count;
    }

    /// Convert popped block handles into `Received` entries without prefetch.
    /// Small blocks use this path; the hardware prefetcher already covers the
    /// short block stride.
    fn takeBlockSamplesPlain(
        self: *Subscriber,
        handles: []const abi.MessageHandle,
        timestamps: []const u64,
        popped: usize,
        want_timestamp: bool,
        check_state: bool,
        lifespan_ns: ?u64,
        out: []Received,
    ) Error!usize {
        var count: usize = 0;
        for (0..popped) |index| {
            const handle = handles[index];
            const block = self.topic.arena.validate(handle) catch |err| {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return err;
            };
            if (check_state and
                block.state.load(.acquire) != @intFromEnum(abi.BlockState.published))
            {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return error.NotPublished;
            }

            const timestamp_ns = if (want_timestamp) timestamps[index] else 0;

            if (lifespan_ns) |lifespan| {
                const now = platform.monotonicNanos();
                if (now > timestamp_ns and now - timestamp_ns > lifespan) {
                    self.topic.arena.release(handle) catch {};
                    _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                    continue;
                }
            }

            out[count] = .{
                .topic = self.topic,
                .handle = handle,
                .payload = self.topic.arena.payloadAtConst(handle.offset, handle.length),
                .kind = .data,
                .flags = 0,
                .timestamp_ns = timestamp_ns,
                .block = block,
            };
            count += 1;
        }
        return count;
    }

    /// Fused pop/convert path for compact block-only rings. The ring slot is
    /// read directly into `out`, so the batch avoids the intermediate
    /// `MessageHandle` and timestamp arrays. Compact rings never carry
    /// timestamps, so the QoS timestamp checks of the generic path do not
    /// apply.
    fn takeCompactBatch(self: *Subscriber, out: []Received) Error!usize {
        const topic = self.topic;
        const header = topic.header;
        const ring = &topic.ring;
        const limit = @min(out.len, max_batch);
        if (limit == 0) return 0;

        self.ensureCache();
        const pos = self.ring.tail.load(.monotonic);
        var available = self.head_cache -% pos;
        if (available == 0) {
            self.head_cache = self.ring.head.load(.acquire);
            available = self.head_cache -% pos;
        }
        const count: usize = @intCast(@min(@as(u64, @intCast(limit)), available));
        if (count == 0) return 0;

        const check_state = topic.arena.check_state;
        var written: usize = 0;
        while (written < count) : (written += 1) {
            const handle = ring.readCompactHandle(pos + written);
            const block = topic.arena.validate(handle) catch |err| {
                // The whole popped range is consumed, matching the generic
                // pop-then-convert path; the bad entry is not retried.
                self.ring.tail.store(pos + count, .release);
                _ = header.dropped_count.fetchAdd(1, .acq_rel);
                return err;
            };
            if (check_state and
                block.state.load(.acquire) != @intFromEnum(abi.BlockState.published))
            {
                self.ring.tail.store(pos + count, .release);
                _ = header.dropped_count.fetchAdd(1, .acq_rel);
                return error.NotPublished;
            }
            out[written] = .{
                .topic = topic,
                .handle = handle,
                .payload = topic.arena.payloadAtConst(handle.offset, handle.length),
                .kind = .data,
                .flags = 0,
                .timestamp_ns = 0,
                .block = block,
            };
        }
        self.ring.tail.store(pos + count, .release);
        return count;
    }

    /// Fused block-only take for MPMC rings. It reserves a run of ready slots
    /// with one tail CAS, copies each handle out of its slot, releases the slot
    /// for reuse, and builds the `Received` in the same loop. The generic path
    /// first fills intermediate handle and timestamp arrays.
    fn takeMpmcBatch(self: *Subscriber, out: []Received) Error!usize {
        const topic = self.topic;
        const header = topic.header;
        const ring = &topic.ring;
        const mask = ring.mask;
        const limit = @min(out.len, max_batch);
        if (limit == 0) return 0;

        var pos = self.ring.tail.load(.monotonic);
        while (true) {
            var n: usize = 0;
            while (n < limit) {
                const sequence = pos + @as(u64, @intCast(n));
                const slot = &ring.slots[sequence & mask];
                if (slot.seq.load(.acquire) != sequence + 1) break;
                n += 1;
            }
            if (n == 0) return 0;

            const new_pos = pos + @as(u64, @intCast(n));
            if (self.ring.tail.cmpxchgWeak(pos, new_pos, .acquire, .monotonic) == null) {
                const check_state = topic.arena.check_state;
                var written: usize = 0;
                while (written < n) : (written += 1) {
                    const sequence = pos + @as(u64, @intCast(written));
                    const slot = &ring.slots[sequence & mask];
                    const handle = slot.payload.handle;
                    // Release the slot as soon as the handle is copied; the
                    // block header, not the slot, is validated next.
                    slot.seq.store(sequence + ring.ring_capacity, .release);

                    const block = topic.arena.validate(handle) catch |err| {
                        ring.releasePopRun(pos, written, n);
                        _ = header.dropped_count.fetchAdd(1, .acq_rel);
                        return err;
                    };
                    if (check_state and
                        block.state.load(.acquire) != @intFromEnum(abi.BlockState.published))
                    {
                        ring.releasePopRun(pos, written, n);
                        _ = header.dropped_count.fetchAdd(1, .acq_rel);
                        return error.NotPublished;
                    }
                    out[written] = .{
                        .topic = topic,
                        .handle = handle,
                        .payload = topic.arena.payloadAtConst(handle.offset, handle.length),
                        .kind = .data,
                        .flags = 0,
                        .timestamp_ns = 0,
                        .block = block,
                    };
                }
                return n;
            }
            pos = self.ring.tail.load(.monotonic);
        }
    }

    /// Take the transient-local latched sample if one exists.
    pub fn takeLatched(self: *Subscriber) Error!?Received {
        return self.topic.takeLatched();
    }

    /// Wait up to the configured QoS deadline. Returns `DeadlineMissed` when
    /// no sample arrives in time, or null when no deadline is configured and
    /// the queue is empty.
    pub fn takeDeadline(self: *Subscriber) Error!?Received {
        const deadline = self.topic.qos.deadline_ns orelse return self.take();
        return (try self.takeBlocking(deadline)) orelse error.DeadlineMissed;
    }

    /// Block until a sample arrives or `timeout_ns` expires (null = wait
    /// forever). In-process topics use a local eventfd; attached topics use the
    /// shared-memory futex word. Returns null on timeout.
    pub fn takeBlocking(self: *Subscriber, timeout_ns: ?u64) Error!?Received {
        const topic = self.topic;
        const header = topic.header;
        const local = topic.wake_event != null and !topic.isShared();

        // Register before the first queue check. A publisher that runs before
        // registration is visible to `take`; one that runs afterwards sees the
        // waiter and signals. This is what lets publishers skip wake syscalls
        // and the wake-sequence update when nobody is blocked.
        if (local) {
            _ = header.waiters.fetchAdd(abi.local_waiter_increment, .acq_rel);
        } else {
            _ = header.waiters.fetchAdd(abi.remote_waiter_increment, .acq_rel);
        }
        defer {
            if (local) {
                _ = header.waiters.fetchSub(abi.local_waiter_increment, .acq_rel);
            } else {
                _ = header.waiters.fetchSub(abi.remote_waiter_increment, .acq_rel);
            }
        }

        const start = platform.epochNanos();
        while (true) {
            const observed = if (local) 0 else topic.wakeSequence();
            if (try self.take()) |received| return received;

            var remaining: ?u64 = null;
            if (timeout_ns) |timeout| {
                const elapsed = platform.epochNanos() -% start;
                if (elapsed >= timeout) return null;
                remaining = timeout - elapsed;
            }
            if (local) {
                _ = try topic.waitEventRegistered(remaining);
            } else {
                topic.waitForWakeRegistered(observed, remaining);
            }
        }
    }

    /// Spin on `take` for `spin_ns` before falling back to `takeBlocking`.
    /// This keeps the hot path syscall-free when the peer is actively
    /// publishing, which is the common low-latency ping-pong case.
    pub fn takeSpinBlocking(self: *Subscriber, timeout_ns: ?u64, spin_ns: u64) Error!?Received {
        // Read the clock lazily: the common ping-pong case finds a sample on
        // the first probe and never pays for clock_gettime.
        var start: u64 = 0;
        var spins: usize = 0;
        while (true) {
            if (try self.take()) |received| return received;
            spins += 1;
            if (spins & 0x3f == 0) {
                if (start == 0) start = platform.epochNanos();
                if (platform.epochNanos() -% start >= spin_ns) break;
            }
            std.atomic.spinLoopHint();
        }
        const elapsed = platform.epochNanos() -% start;
        var remaining: ?u64 = null;
        if (timeout_ns) |timeout| {
            if (elapsed >= timeout) return null;
            remaining = timeout - elapsed;
        }
        return self.takeBlocking(remaining);
    }
};

test "topic: local eventfd is exposed and published samples are visible" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-eventfd",
        .block_size = 1024,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    try std.testing.expect(topic.wakeFd() != null);
    var publisher = topic.publisher();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("wake"));

    var subscriber = topic.subscriber();
    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings("wake", received.payload);
}

test "topic: takeBlocking wakes a blocked subscriber through eventfd" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-eventfd-block",
        .block_size = 1024,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var subscriber = topic.subscriber();
    const PublisherThread = struct {
        fn run(target: *Topic) void {
            platform.sleepNanos(2_000_000);
            var publisher = target.publisher();
            _ = publisher.publishSlice("late") catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, PublisherThread.run, .{topic});
    defer thread.join();

    var received = (try subscriber.takeBlocking(1_000_000_000)) orelse return error.TestUnexpectedResult;
    defer received.release();
    try std.testing.expectEqualStrings("late", received.payload);
}

test "topic: loanBatch and publishBatch round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-batch-publish",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loans: [4]Loan = undefined;
    const count = publisher.loanBatch(&loans);
    try std.testing.expectEqual(@as(usize, 4), count);
    for (loans[0..count]) |*pending| {
        try pending.setLength(1);
    }

    const pushed = try publisher.publishBatch(loans[0..count]);
    try std.testing.expectEqual(@as(usize, 4), pushed);

    var batch: [4]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), taken);
    Received.releaseBatch(batch[0..taken]);
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
}

test "topic: publishBatchTrusted round trip on a flat no-stats topic" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-trusted-batch",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    // The trusted path only engages when the allocator is flat, statistics
    // are disabled and the topic is not a single-block direct topic.
    try std.testing.expect(topic.arena.flat);
    try std.testing.expect(topic.compact_ring);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loans: [5]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 5);
    try std.testing.expectEqual(@as(usize, 5), count);
    for (loans[0..count], 0..) |*loan, index| {
        @memset(loan.payload[0..5], 'a' + @as(u8, @intCast(index)));
    }

    try std.testing.expectEqual(@as(usize, 5), try publisher.publishBatchTrusted(loans[0..count]));

    var batch: [5]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 5), taken);
    for (batch[0..taken], 0..) |received, index| {
        const expected: u8 = 'a' + @as(u8, @intCast(index));
        try std.testing.expectEqual(@as(usize, 5), received.payload.len);
        for (received.payload) |byte| try std.testing.expectEqual(expected, byte);
    }
    Received.releaseBatch(batch[0..taken]);

    // Released blocks must return to the flat free list and be reusable.
    var reused: [5]Loan = undefined;
    const reused_count = try publisher.loanBatchSized(&reused, 1);
    try std.testing.expectEqual(@as(usize, 5), reused_count);
    try std.testing.expectEqual(@as(usize, 5), try publisher.publishBatchTrusted(reused[0..reused_count]));

    const drained = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 5), drained);
    for (batch[0..drained]) |received| {
        try std.testing.expectEqual(@as(usize, 1), received.payload.len);
    }
    Received.releaseBatch(batch[0..drained]);
}

test "topic: takeBatch and releaseBatch round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-batch",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("batch"));
    }

    var batch: [4]Received = undefined;
    const count = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), count);
    Received.releaseBatch(batch[0..count]);
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
}

test "topic: multi-KiB block batch uses the prefetch path" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-prefetch",
        .block_size = 4096,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        // Transient-local keeps the intrusive free list (non-flat), which is
        // the configuration that still needs block-header prefetching.
        .qos = .{ .history = .keep_all, .overflow = .block, .durability = .transient_local },
    });
    defer topic.deinit();
    try std.testing.expect(topic.prefetch_block_headers);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loans: [6]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 8);
    try std.testing.expectEqual(@as(usize, 6), count);
    for (loans[0..count]) |*loan| {
        @memcpy(loan.payload[0..8], "prefetch");
    }
    try std.testing.expectEqual(@as(usize, 6), try publisher.publishBatch(loans[0..count]));

    var batch: [6]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 6), taken);
    defer Received.releaseBatch(batch[0..taken]);
    for (batch[0..taken]) |received| {
        try std.testing.expectEqualStrings("prefetch", received.payload);
    }
}

test "topic: prefetch path ignores out-of-range offsets" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-prefetch-bounds",
        .block_size = 4096,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        // A deadline disables the compact ring so the test can inject forged
        // entries through the sequence-word writer below; transient-local
        // keeps the topic non-flat so it uses the prefetch path.
        .qos = .{
            .history = .keep_all,
            .overflow = .block,
            .deadline_ns = 1_000_000_000,
            .durability = .transient_local,
        },
    });
    defer topic.deinit();
    try std.testing.expect(topic.prefetch_block_headers);
    try std.testing.expect(!topic.compact_ring);

    var subscriber = topic.subscriber();
    var index: usize = 0;
    while (index < 5) : (index += 1) {
        const forged = abi.MessageHandle{
            .segment_id = topic.segmentId(),
            .generation = 1,
            .offset = topic.segment.memory.len + index * 4096,
            .length = 8,
        };
        try topic.ring.tryPush(&.{ .handle = forged, .kind = .data, .flags = 0, .timestamp_ns = 0 });
    }

    var batch: [8]Received = undefined;
    try std.testing.expectError(error.InvalidOffset, subscriber.takeBatch(&batch));
}

test "topic: inline small payload round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 4,
        .spsc = true,
        .inline_max_bytes = 32,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(@as(u16, 32), topic.inline_max_bytes);
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("hello inline"));

    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqual(abi.MessageKind.inline_payload, received.kind);
    try std.testing.expectEqualStrings("hello inline", received.payload);
}

test "topic: inline batch publish and take round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline-batch",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 128,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var buffers: [100][8]u8 = undefined;
    var slices: [100][]const u8 = undefined;
    for (&slices, 0..) |*slice, index| {
        slice.* = std.fmt.bufPrint(&buffers[index], "m{d}", .{index}) catch unreachable;
    }

    var published: usize = 0;
    while (published < slices.len) {
        const pushed = try publisher.publishSliceBatch(slices[published..]);
        try std.testing.expect(pushed > 0);
        published += pushed;
    }
    try std.testing.expectEqual(@as(usize, slices.len), published);

    var batch: [32]Received = undefined;
    var taken_total: usize = 0;
    while (taken_total < slices.len) {
        const taken = try subscriber.takeBatch(&batch);
        try std.testing.expect(taken > 0);
        for (batch[0..taken], 0..) |received, index| {
            try std.testing.expectEqual(abi.MessageKind.inline_payload, received.kind);
            try std.testing.expectEqualStrings(slices[taken_total + index], received.payload);
        }
        Received.releaseBatch(batch[0..taken]);
        taken_total += taken;
    }
    try std.testing.expectEqual(@as(usize, slices.len), taken_total);
}

test "topic: inline batch keeps per-sample payload buffers" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline-batch-buffers",
        .block_size = 256,
        .block_count = 4,
        .ring_capacity = 8,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    const payloads = [_][]const u8{ "m0", "m1", "m2", "m3" };
    try std.testing.expectEqual(@as(usize, 4), try publisher.publishSliceBatch(&payloads));

    var batch: [4]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), taken);
    try std.testing.expectEqualStrings("m0", batch[0].payload);
    try std.testing.expectEqualStrings("m1", batch[1].payload);
    try std.testing.expectEqualStrings("m2", batch[2].payload);
    try std.testing.expectEqualStrings("m3", batch[3].payload);
    try std.testing.expect(batch[0].payload.ptr != batch[1].payload.ptr);
    try std.testing.expect(batch[1].payload.ptr != batch[2].payload.ptr);
}

test "topic: inline batch stops at an oversized payload" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline-batch-limit",
        .block_size = 256,
        .block_count = 4,
        .ring_capacity = 8,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    const payloads = [_][]const u8{ "tiny", "this-is-too-long" };
    try std.testing.expectEqual(@as(usize, 1), try publisher.publishSliceBatch(&payloads));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("this-is-too-long"));

    var first = (try subscriber.take()).?;
    defer first.release();
    try std.testing.expectEqual(abi.MessageKind.inline_payload, first.kind);
    try std.testing.expectEqualStrings("tiny", first.payload);

    var second = (try subscriber.take()).?;
    defer second.release();
    try std.testing.expectEqual(abi.MessageKind.data, second.kind);
    try std.testing.expectEqualStrings("this-is-too-long", second.payload);
}

test "topic: block batch publish after inline reuses ring slots safely" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline-then-block",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    // Fill every ring slot with an inline sample, then drain them so the slots
    // are reused by the following block batch.
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("inline"));
        var received = (try subscriber.take()).?;
        defer received.release();
        try std.testing.expectEqual(abi.MessageKind.inline_payload, received.kind);
        try std.testing.expectEqualStrings("inline", received.payload);
    }

    var loans: [4]Loan = undefined;
    const count = publisher.loanBatch(&loans);
    try std.testing.expectEqual(@as(usize, 4), count);
    for (loans[0..count]) |*pending| {
        @memcpy(pending.payload[0..6], "block!");
        try pending.setLength(6);
    }
    try std.testing.expectEqual(@as(usize, 4), try publisher.publishBatch(loans[0..count]));

    var batch: [4]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), taken);
    defer Received.releaseBatch(batch[0..taken]);
    for (batch[0..taken]) |received| {
        try std.testing.expectEqual(abi.MessageKind.data, received.kind);
        try std.testing.expectEqualStrings("block!", received.payload);
    }
}

test "topic: spsc single-block round trip without stats" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-spsc",
        .block_size = 1024,
        .block_count = 1,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = false,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("spsc"));

    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings("spsc", received.payload);
    try std.testing.expectEqual(@as(u64, 0), topic.stats().published_total);
}

test "topic: loan/publish/take/release keeps payload bytes zero-copy" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-roundtrip",
        .block_size = 1024,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loan = try publisher.loan();
    const bytes = "hello commz";
    @memcpy(loan.payload[0..bytes.len], bytes);
    try loan.setLength(bytes.len);
    try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));

    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings(bytes, received.payload);
    try std.testing.expectEqual(abi.MessageKind.data, received.kind);

    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
}

test "topic: drop_newest frees the rejected loan and counts the drop" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-drop-newest",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 2,
        .qos = .{ .overflow = .drop_newest },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("a"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("b"));
    try std.testing.expectEqual(PublishResult.dropped_newest, try publisher.publishSlice("c"));
    try std.testing.expectEqual(@as(u64, 1), topic.stats().dropped_total);
    try std.testing.expectEqual(@as(u64, 2), topic.stats().queued);
}

test "topic: drop_oldest evicts the oldest sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-drop-oldest",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 2,
        .qos = .{ .overflow = .drop_oldest },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("old"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("mid"));
    try std.testing.expectEqual(PublishResult.dropped_oldest, try publisher.publishSlice("new"));
    try std.testing.expectEqual(@as(u64, 1), topic.stats().dropped_total);

    var first = (try subscriber.take()).?;
    defer first.release();
    try std.testing.expectEqualStrings("mid", first.payload);
    var second = (try subscriber.take()).?;
    defer second.release();
    try std.testing.expectEqualStrings("new", second.payload);
}

test "topic: block policy leaves the loan retryable" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-block",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 2,
        .qos = .{ .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("a"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("b"));
    try std.testing.expectEqual(PublishResult.would_block, try publisher.publishSlice("c"));

    var received = (try subscriber.take()).?;
    received.release();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("d"));
}

test "topic: forged ring entry is rejected without touching the payload" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-forged",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var subscriber = topic.subscriber();
    const forged = abi.MessageHandle{
        .segment_id = topic.segmentId(),
        .generation = 1,
        .offset = topic.header.data_offset,
        .length = 8,
    };
    try topic.ring.tryPush(&.{ .handle = forged, .kind = .data, .flags = 0, .timestamp_ns = 0 });
    try std.testing.expectError(error.StaleHandle, subscriber.take());
}

test "topic: takeBlocking returns immediately when data is queued" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-blocking",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("ready"));

    var received = (try subscriber.takeBlocking(10_000_000)).?;
    defer received.release();
    try std.testing.expectEqualStrings("ready", received.payload);
}

test "topic: takeBlocking times out on an empty queue" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-timeout",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var subscriber = topic.subscriber();
    const start = platform.epochNanos();
    try std.testing.expectEqual(@as(?Received, null), try subscriber.takeBlocking(2_000_000));
    try std.testing.expect(platform.epochNanos() - start >= 1_000_000);
}

test "topic: keep_last history depth bounds the queue" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-depth",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 8,
        .qos = .{ .history = .keep_last, .depth = 2, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("a"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("b"));
    try std.testing.expectEqual(PublishResult.dropped_oldest, try publisher.publishSlice("c"));
    try std.testing.expectEqual(@as(u64, 2), topic.stats().queued);
    try std.testing.expectEqual(@as(u64, 1), topic.stats().dropped_total);

    var first = (try subscriber.take()).?;
    defer first.release();
    try std.testing.expectEqualStrings("b", first.payload);
    var second = (try subscriber.take()).?;
    defer second.release();
    try std.testing.expectEqualStrings("c", second.payload);
}

test "topic: best_effort degrades block to drop_newest" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-best-effort",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 2,
        .qos = .{ .reliability = .best_effort, .overflow = .block, .history = .keep_all },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("a"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("b"));
    try std.testing.expectEqual(PublishResult.dropped_newest, try publisher.publishSlice("c"));
}

test "topic: lifespan expiry drops the sample on take" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-lifespan",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .qos = .{ .lifespan_ns = 1_000 },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("old"));
    platform.sleepNanos(2_000_000);

    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());
    try std.testing.expectEqual(@as(u64, 1), topic.stats().dropped_total);
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
}

test "topic: transient_local latch survives queue release and updates" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-transient",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .qos = .{ .durability = .transient_local, .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("first"));
    var queued = (try subscriber.take()).?;
    queued.release();

    var new_subscriber = topic.subscriber();
    var latched = (try new_subscriber.takeLatched()).?;
    try std.testing.expectEqualStrings("first", latched.payload);
    latched.release();

    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("second"));
    var queued_second = (try subscriber.take()).?;
    queued_second.release();
    var latched_second = (try new_subscriber.takeLatched()).?;
    try std.testing.expectEqualStrings("second", latched_second.payload);
    latched_second.release();

    topic.clearLatch();
    try std.testing.expectEqual(@as(u64, 0), topic.stats().outstanding_blocks);
    try std.testing.expectEqual(topic.stats().block_count, topic.stats().free_blocks);
}

test "topic: volatile topics expose no latched sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-volatile",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    _ = try publisher.publishSlice("x");
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(@as(?Received, null), try subscriber.takeLatched());
}

test "topic: heartbeat liveliness and deadline reporting" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-liveness",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .qos = .{ .deadline_ns = 1_000_000, .liveliness_lease_ns = 1_000_000 },
    });
    defer topic.deinit();

    topic.heartbeat();
    try std.testing.expect(topic.livelinessAlive(10_000_000));
    try std.testing.expect(!topic.livelinessExpired());
    platform.sleepNanos(2_000_000);
    try std.testing.expect(!topic.livelinessAlive(1_000_000));
    try std.testing.expect(topic.livelinessExpired());

    // Automatic liveliness is refreshed by publish, without an explicit
    // heartbeat.
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("x");
    const published_at = platform.epochNanos();
    try std.testing.expect(topic.livelinessAlive(1_000_000));
    try std.testing.expect(!topic.livelinessExpired());
    try std.testing.expect(!topic.deadlineMissed(published_at));
    platform.sleepNanos(2_000_000);
    try std.testing.expect(topic.deadlineMissed(platform.epochNanos()));
    try std.testing.expect(topic.livelinessExpired());
}

test "topic: deadline QoS rejects an empty wait" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-deadline",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .qos = .{ .deadline_ns = 1_000_000 },
    });
    defer topic.deinit();

    var subscriber = topic.subscriber();
    try std.testing.expectError(error.DeadlineMissed, subscriber.takeDeadline());
    var publisher = topic.publisher();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("on-time"));
    var received = (try subscriber.takeDeadline()).?;
    defer received.release();
    try std.testing.expectEqualStrings("on-time", received.payload);
}

test "topic: mpmc batch stress preserves every message" {
    const Stress = struct {
        const Ctx = struct {
            topic: *Topic,
            producers: usize,
            consumers: usize,
            total: usize,
            per_producer: usize,
            ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            ready_target: u32,
            go: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            consumed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            producers_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            sequences: [4]std.ArrayList(u64) = .{ .empty, .empty, .empty, .empty },
            allocator: std.mem.Allocator,
        };

        fn waitForGo(ctx: *Ctx) void {
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < ctx.ready_target) std.atomic.spinLoopHint();
            while (!ctx.go.load(.acquire)) std.atomic.spinLoopHint();
        }

        fn producer(ctx: *Ctx, index: usize) void {
            var publisher = ctx.topic.publisher();
            var loans: [16]Loan = undefined;
            waitForGo(ctx);

            const start_index = index * ctx.per_producer;
            const end_index = start_index + ctx.per_producer;
            var sequence = start_index;
            while (sequence < end_index) {
                const want = @min(loans.len, end_index - sequence);
                const count = publisher.loanBatch(loans[0..want]);
                if (count == 0) {
                    std.Thread.yield() catch {};
                    continue;
                }
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    var value = sequence + i;
                    loans[i].setLength(8) catch @panic("stress setLength failed");
                    @memcpy(loans[i].payload[0..8], std.mem.asBytes(&value));
                }
                const pushed = publisher.publishBatch(loans[0..count]) catch @panic("stress publishBatch failed");
                sequence += pushed;
                if (pushed < count) {
                    for (loans[pushed..count]) |*loan| publisher.cancel(loan);
                }
            }
            _ = ctx.producers_done.fetchAdd(1, .acq_rel);
        }

        fn consumer(ctx: *Ctx, index: usize) void {
            var subscriber = ctx.topic.subscriber();
            var batch: [32]Received = undefined;
            waitForGo(ctx);

            const start = platform.monotonicNanos();
            while (true) {
                if (ctx.consumed.load(.acquire) >= ctx.total) break;
                const count = subscriber.takeBatch(&batch) catch @panic("stress takeBatch failed");
                if (count > 0) {
                    var i: usize = 0;
                    while (i < count) : (i += 1) {
                        const sequence = std.mem.bytesToValue(u64, batch[i].payload[0..8]);
                        ctx.sequences[index].append(ctx.allocator, sequence) catch @panic("stress append failed");
                    }
                    Received.releaseBatch(batch[0..count]);
                    _ = ctx.consumed.fetchAdd(count, .acq_rel);
                } else {
                    if (ctx.producers_done.load(.acquire) == ctx.producers and
                        ctx.consumed.load(.acquire) >= ctx.total) break;
                    if (platform.monotonicNanos() - start > 10_000_000_000) {
                        @panic("mpmc stress timeout");
                    }
                    std.Thread.yield() catch {};
                }
            }
        }
    };

    const producers: usize = 4;
    const consumers: usize = 4;
    const per_producer: usize = 5_000;
    const total = producers * per_producer;
    const allocator = std.heap.page_allocator;

    var topic = try Topic.create(allocator, .{
        .name = "topic-mpmc-stress",
        .block_size = 128,
        .block_count = 256,
        .ring_capacity = 256,
        .spsc = false,
        .track_stats = false,
        .inline_max_bytes = 0,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var ctx = Stress.Ctx{
        .topic = topic,
        .producers = producers,
        .consumers = consumers,
        .total = total,
        .per_producer = per_producer,
        .ready_target = @intCast(producers + consumers),
        .allocator = allocator,
    };
    defer {
        for (&ctx.sequences) |*list| list.deinit(allocator);
    }

    var threads: [8]std.Thread = undefined;
    var thread_count: usize = 0;
    var index: usize = 0;
    while (index < producers) : (index += 1) {
        threads[thread_count] = try std.Thread.spawn(.{}, Stress.producer, .{ &ctx, index });
        thread_count += 1;
    }
    index = 0;
    while (index < consumers) : (index += 1) {
        threads[thread_count] = try std.Thread.spawn(.{}, Stress.consumer, .{ &ctx, index });
        thread_count += 1;
    }

    while (ctx.ready.load(.acquire) < ctx.ready_target) std.atomic.spinLoopHint();
    ctx.go.store(true, .release);
    for (threads[0..thread_count]) |thread| thread.join();

    var all: std.ArrayList(u64) = .empty;
    defer all.deinit(allocator);
    for (&ctx.sequences) |*list| {
        try all.appendSlice(allocator, list.items);
    }
    try std.testing.expectEqual(total, all.items.len);
    std.mem.sort(u64, all.items, {}, std.sort.asc(u64));
    for (all.items, 0..) |value, expected| {
        try std.testing.expectEqual(@as(u64, @intCast(expected)), value);
    }
}

test "topic: takeBlocking is woken by a publish from another thread" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-wakeup",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    const Producer = struct {
        fn run(target: *Topic) void {
            platform.sleepNanos(2_000_000);
            var publisher = target.publisher();
            _ = publisher.publishSlice("wake") catch {};
        }
    };
    const producer = try std.Thread.spawn(.{}, Producer.run, .{topic});
    defer producer.join();

    var subscriber = topic.subscriber();
    const start = platform.epochNanos();
    var received = (try subscriber.takeBlocking(1_000_000_000)) orelse return error.MissingSample;
    defer received.release();
    try std.testing.expectEqualStrings("wake", received.payload);
    try std.testing.expect(platform.epochNanos() - start >= 1_000_000);
}

test "topic: direct single-block handoff round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .inline_max_bytes = 32,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.direct);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    // Inline storage is ignored on direct topics; the block path is used.
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("hello direct"));
    var received = (try subscriber.take()).?;
    try std.testing.expectEqual(abi.MessageKind.data, received.kind);
    try std.testing.expectEqualStrings("hello direct", received.payload);

    // A sample that has been taken but not released is not handed out twice.
    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());
    try std.testing.expectError(error.Exhausted, publisher.loan());

    received.release();
    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());

    // The block is reusable after release, with a new generation.
    var loan = try publisher.loan();
    @memcpy(loan.payload[0..3], "abc");
    try loan.setLength(3);
    try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    var second = (try subscriber.take()).?;
    defer second.release();
    try std.testing.expectEqualStrings("abc", second.payload);
    try std.testing.expect(second.handle.generation != received.handle.generation);
}

test "topic: direct cancel invalidates the loan handle" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-cancel",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loan = try publisher.loan();
    const cancelled = loan.handle;
    publisher.cancel(&loan);

    // The cancelled handle is stale and cannot release the block.
    try std.testing.expectError(error.StaleHandle, topic.arena.validate(cancelled));
    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());

    var next = try publisher.loan();
    try std.testing.expect(next.handle.generation != cancelled.generation);
    publisher.cancel(&next);
}

test "topic: direct stats report the queued sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-stats",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("q"));
    try std.testing.expectEqual(@as(u64, 1), topic.stats().queued);
    var received = (try subscriber.take()).?;
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
    received.release();
    try std.testing.expectEqual(@as(u64, 1), topic.stats().free_blocks);
}

test "topic: direct takeBlocking is woken by a publish" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-wake",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    const Producer = struct {
        fn run(target: *Topic) void {
            platform.sleepNanos(2_000_000);
            var publisher = target.publisher();
            _ = publisher.publishSlice("direct wake") catch {};
        }
    };
    const producer = try std.Thread.spawn(.{}, Producer.run, .{topic});
    defer producer.join();

    var subscriber = topic.subscriber();
    var received = (try subscriber.takeBlocking(1_000_000_000)) orelse return error.MissingSample;
    defer received.release();
    try std.testing.expectEqualStrings("direct wake", received.payload);
}

test "topic: direct eligibility is restricted to safe configurations" {
    var not_keep_all = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-no-history",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .qos = .{ .history = .keep_last, .depth = 2, .overflow = .block },
    });
    defer not_keep_all.deinit();
    try std.testing.expect(!not_keep_all.direct);

    var not_spsc = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-no-spsc",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer not_spsc.deinit();
    try std.testing.expect(!not_spsc.direct);

    var transient = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-transient",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block, .durability = .transient_local },
    });
    defer transient.deinit();
    try std.testing.expect(!transient.direct);
}

test "topic: direct handoff two-thread stress preserves every message" {
    const iterations: usize = 200_000;
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-stress",
        .block_size = 128,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.direct);

    const Context = struct {
        topic: *Topic,
        iterations: usize,
        ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn producer(ctx: *@This()) void {
            var publisher = ctx.topic.publisher();
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var sequence: u64 = 0;
            while (sequence < ctx.iterations) : (sequence += 1) {
                var loan = publisher.loan() catch {
                    std.atomic.spinLoopHint();
                    sequence -%= 1;
                    continue;
                };
                const bytes = std.mem.asBytes(&sequence);
                @memcpy(loan.payload[0..bytes.len], bytes);
                loan.setLength(bytes.len) catch {
                    publisher.cancel(&loan);
                    ctx.failed.store(true, .release);
                    return;
                };
                const result = publisher.publish(&loan) catch {
                    publisher.cancel(&loan);
                    ctx.failed.store(true, .release);
                    return;
                };
                if (result != .published) {
                    publisher.cancel(&loan);
                    ctx.failed.store(true, .release);
                    return;
                }
            }
        }

        fn consumer(ctx: *@This()) void {
            var subscriber = ctx.topic.subscriber();
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var expected: u64 = 0;
            while (expected < ctx.iterations) {
                var received = (subscriber.takeSpinBlocking(5_000_000_000, 1_000_000) catch {
                    ctx.failed.store(true, .release);
                    return;
                }) orelse {
                    ctx.failed.store(true, .release);
                    return;
                };
                const value = std.mem.bytesToValue(u64, received.payload[0..8]);
                if (value != expected) {
                    received.release();
                    ctx.failed.store(true, .release);
                    return;
                }
                received.release();
                expected += 1;
            }
        }
    };

    var ctx = Context{ .topic = topic, .iterations = iterations };
    const consumer_thread = try std.Thread.spawn(.{}, Context.consumer, .{&ctx});
    const producer_thread = try std.Thread.spawn(.{}, Context.producer, .{&ctx});
    producer_thread.join();
    consumer_thread.join();

    try std.testing.expect(!ctx.failed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
}

test "topic: flat free list repeated batch reuse" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-flat-reuse",
        .block_size = 128,
        .block_count = 256,
        .ring_capacity = 256,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loans: [32]Loan = undefined;
    var batch: [32]Received = undefined;

    var i: usize = 0;
    while (i < 20000) : (i += 32) {
        const count = publisher.loanBatch(&loans);
        try std.testing.expectEqual(@as(usize, 32), count);
        for (loans[0..count]) |*loan| try loan.setLength(8);
        const pushed = try publisher.publishBatch(loans[0..count]);
        try std.testing.expectEqual(@as(usize, 32), pushed);
        const taken = try subscriber.takeBatch(&batch);
        try std.testing.expectEqual(@as(usize, 32), taken);
        Received.releaseBatch(batch[0..taken]);
    }
}

test "topic: producer clamps an overrun free list" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-flat-clamp",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);

    // Forge a corrupted free list: all eight entries are free, but the tail
    // claims sixteen. The consumer no longer loads `free_head` on its push
    // path, so the producer must clamp instead of reading overwritten slots.
    topic.header.free_tail.store(16, .release);

    var publisher = topic.publisher();
    var loans: [8]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 1);
    try std.testing.expectEqual(@as(usize, 8), count);

    var seen = [_]bool{false} ** 8;
    for (loans[0..count]) |loan| {
        const relative = loan.handle.offset - topic.header.data_offset;
        const index: usize = @intCast(relative / topic.header.block_size);
        try std.testing.expect(index < seen.len);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
    }
}

test "topic: flat free list two-thread batch stress" {
    const iterations: usize = 200_000;
    const batch_size: usize = 8;
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-flat-stress",
        .block_size = 128,
        .block_count = 64,
        .ring_capacity = 64,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);

    const Context = struct {
        topic: *Topic,
        iterations: usize,
        ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn producer(ctx: *@This()) void {
            var publisher = ctx.topic.publisher();
            var loans: [batch_size]Loan = undefined;
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var sequence: u64 = 0;
            while (sequence < ctx.iterations) {
                const want = @min(batch_size, ctx.iterations - sequence);
                const count = publisher.loanBatch(loans[0..want]);
                if (count == 0) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                for (loans[0..count], 0..) |*loan, index| {
                    var value = sequence + index;
                    @memcpy(loan.payload[0..8], std.mem.asBytes(&value));
                    loan.setLength(8) catch {
                        publisher.cancel(loan);
                        ctx.failed.store(true, .release);
                        return;
                    };
                }
                const pushed = publisher.publishBatch(loans[0..count]) catch {
                    for (loans[0..count]) |*loan| publisher.cancel(loan);
                    ctx.failed.store(true, .release);
                    return;
                };
                sequence += pushed;
                for (loans[pushed..count]) |*loan| publisher.cancel(loan);
                if (pushed == 0) std.atomic.spinLoopHint();
            }
        }

        fn consumer(ctx: *@This()) void {
            var subscriber = ctx.topic.subscriber();
            var batch: [batch_size]Received = undefined;
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var expected: u64 = 0;
            while (expected < ctx.iterations) {
                var count = subscriber.takeBatch(&batch) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (count == 0) {
                    const received = (subscriber.takeSpinBlocking(5_000_000_000, 1_000_000) catch {
                        ctx.failed.store(true, .release);
                        return;
                    }) orelse {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    batch[0] = received;
                    count = 1;
                }
                for (batch[0..count]) |sample| {
                    const value = std.mem.bytesToValue(u64, sample.payload[0..8]);
                    if (value != expected) {
                        Received.releaseBatch(batch[0..count]);
                        ctx.failed.store(true, .release);
                        return;
                    }
                    expected += 1;
                }
                Received.releaseBatch(batch[0..count]);
            }
        }
    };

    var ctx = Context{ .topic = topic, .iterations = iterations };
    const consumer_thread = try std.Thread.spawn(.{}, Context.consumer, .{&ctx});
    const producer_thread = try std.Thread.spawn(.{}, Context.producer, .{&ctx});
    producer_thread.join();
    consumer_thread.join();

    try std.testing.expect(!ctx.failed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
    try std.testing.expectEqual(topic.stats().block_count, topic.stats().free_blocks);
}

test "topic: mixed inline and block batch two-thread stress" {
    const rounds: usize = 20_000;
    const per_round: usize = 8; // four inline + four block samples
    const half: usize = per_round / 2;
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-mixed-stress",
        .block_size = 128,
        .block_count = 64,
        .ring_capacity = 64,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    const Context = struct {
        topic: *Topic,
        rounds: usize,
        ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn payload(buf: []u8, prefix: u8, sequence: usize) []const u8 {
            return std.fmt.bufPrint(buf, "{c}{d}", .{ prefix, sequence }) catch {
                return buf[0..0];
            };
        }

        fn producer(ctx: *@This()) void {
            var publisher = ctx.topic.publisher();
            var loans: [half]Loan = undefined;
            var inline_bufs: [half][16]u8 = undefined;
            var inline_slices: [half][]const u8 = undefined;
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var round: usize = 0;
            while (round < ctx.rounds) : (round += 1) {
                const base = round * half;
                for (&inline_slices, 0..) |*slice, index| {
                    slice.* = payload(&inline_bufs[index], 'i', base + index);
                }
                var inline_done: usize = 0;
                while (inline_done < half) {
                    const pushed = publisher.publishSliceBatch(inline_slices[inline_done..]) catch {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    if (pushed == 0) {
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    inline_done += pushed;
                }

                var block_done: usize = 0;
                while (block_done < half) {
                    const want = half - block_done;
                    const count = publisher.loanBatch(loans[0..want]);
                    if (count == 0) {
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    for (loans[0..count], 0..) |*loan, index| {
                        const bytes = payload(loan.payload[0..16], 'b', base + block_done + index);
                        loan.setLength(bytes.len) catch {
                            publisher.cancel(loan);
                            ctx.failed.store(true, .release);
                            return;
                        };
                    }
                    const pushed = publisher.publishBatch(loans[0..count]) catch {
                        for (loans[0..count]) |*loan| publisher.cancel(loan);
                        ctx.failed.store(true, .release);
                        return;
                    };
                    block_done += pushed;
                    for (loans[pushed..count]) |*loan| publisher.cancel(loan);
                    if (pushed == 0) std.atomic.spinLoopHint();
                }
            }
        }

        fn consumer(ctx: *@This()) void {
            var subscriber = ctx.topic.subscriber();
            var batch: [16]Received = undefined;
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            const total = ctx.rounds * per_round;
            var expected: usize = 0;
            while (expected < total) {
                var count = subscriber.takeBatch(&batch) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (count == 0) {
                    const received = (subscriber.takeSpinBlocking(5_000_000_000, 1_000_000) catch {
                        ctx.failed.store(true, .release);
                        return;
                    }) orelse {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    batch[0] = received;
                    count = 1;
                }
                for (batch[0..count]) |sample| {
                    const round = expected / per_round;
                    const position = expected % per_round;
                    const sequence = round * half + (position % half);
                    var expected_buf: [16]u8 = undefined;
                    const expected_payload = payload(&expected_buf, if (position < half) 'i' else 'b', sequence);
                    const expected_kind: abi.MessageKind =
                        if (position < half) .inline_payload else .data;
                    if (sample.kind != expected_kind or
                        !std.mem.eql(u8, sample.payload, expected_payload))
                    {
                        Received.releaseBatch(batch[0..count]);
                        ctx.failed.store(true, .release);
                        return;
                    }
                    expected += 1;
                }
                Received.releaseBatch(batch[0..count]);
            }
        }
    };

    var ctx = Context{ .topic = topic, .rounds = rounds };
    const consumer_thread = try std.Thread.spawn(.{}, Context.consumer, .{&ctx});
    const producer_thread = try std.Thread.spawn(.{}, Context.producer, .{&ctx});
    producer_thread.join();
    consumer_thread.join();

    try std.testing.expect(!ctx.failed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
    try std.testing.expectEqual(topic.stats().block_count, topic.stats().free_blocks);
}

test "topic: compact ring packs two handles per slot" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-compact",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);
    try std.testing.expectEqual(@as(u64, 8), topic.ring.logicalCapacity());

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    // Single-entry path: one handle in the first compact slot half.
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("single"));
    var one = (try subscriber.take()) orelse return error.MissingSample;
    try std.testing.expectEqualStrings("single", one.payload);
    one.release();

    // Batch path: two handles share each 64-byte slot.
    var loans: [4]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 5);
    try std.testing.expectEqual(@as(usize, 4), count);
    for (loans[0..count], 0..) |*loan, index| {
        @memset(loan.payload[0..5], 'a' + @as(u8, @intCast(index)));
    }
    try std.testing.expectEqual(@as(usize, 4), try publisher.publishBatch(loans[0..count]));

    var batch: [4]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), taken);
    defer Received.releaseBatch(batch[0..taken]);
    for (batch[0..taken], 0..) |received, index| {
        const expected: u8 = 'a' + @as(u8, @intCast(index));
        try std.testing.expectEqual(@as(usize, 5), received.payload.len);
        for (received.payload) |byte| try std.testing.expectEqual(expected, byte);
    }

    // A timestamp-consuming QoS cannot attach to a compact segment.
    const fd = std.c.dup(topic.segmentFd());
    if (fd < 0) return error.DupFailed;
    try std.testing.expectError(
        error.InvalidConfiguration,
        Topic.attach(std.testing.allocator, fd, .{
            .history = .keep_all,
            .overflow = .block,
            .deadline_ns = 1_000_000,
        }),
    );
}

test "topic: compact ring survives reclaim" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-compact-reclaim",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("before"));
    var first = (try subscriber.take()) orelse return error.MissingSample;
    try std.testing.expectEqualStrings("before", first.payload);
    first.release();

    // Reclaim bumps the segment generation and zeroes the compact slots; the
    // publisher/subscriber caches must refresh on their next operation.
    try topic.reclaim(true);
    try std.testing.expect(topic.compact_ring);

    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("after"));
    var second = (try subscriber.take()) orelse return error.MissingSample;
    defer second.release();
    try std.testing.expectEqualStrings("after", second.payload);
}

test "topic: flat free list works across an attached segment" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-flat-attach",
        .block_size = 128,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);

    const fd = std.c.dup(topic.segmentFd());
    if (fd < 0) return error.DupFailed;
    var attached = try Topic.attach(std.testing.allocator, fd, .{ .history = .keep_all, .overflow = .block });
    defer attached.deinit();
    try std.testing.expect(attached.arena.flat);

    var publisher = attached.publisher();
    var subscriber = topic.subscriber();

    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var loan = try publisher.loan();
        var value = i;
        @memcpy(loan.payload[0..8], std.mem.asBytes(&value));
        try loan.setLength(8);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));

        var received = (try subscriber.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(@as(usize, i), std.mem.bytesToValue(u64, received.payload[0..8]));
        received.release();
    }
}

test "topic: trusted_local skips generation checks until the segment is shared" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-trusted-local",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .trusted_local = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);
    try std.testing.expect(topic.arena.trusted_local);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loan = try publisher.loan();
    try loan.setLength(1);
    loan.payload[0] = 7;
    try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));

    var received = (try subscriber.take()) orelse return error.MissingSample;
    const stale = received.handle;
    received.release();

    // Trusted local mode: the freed handle is accepted because the segment is
    // not shared and the ring slot is the publication signal.
    _ = try topic.arena.validate(stale);

    // Sharing the segment restores the generation check, so the same handle is
    // rejected as stale.
    topic.markShared();
    try std.testing.expectError(error.StaleHandle, topic.arena.validate(stale));

    // The default configuration never takes the shortcut.
    var checked = try Topic.create(std.testing.allocator, .{
        .name = "topic-checked-local",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer checked.deinit();
    try std.testing.expect(!checked.arena.trusted_local);

    var checked_publisher = checked.publisher();
    var checked_subscriber = checked.subscriber();
    var checked_loan = try checked_publisher.loan();
    try checked_loan.setLength(1);
    try std.testing.expectEqual(PublishResult.published, try checked_publisher.publish(&checked_loan));
    var checked_received = (try checked_subscriber.take()) orelse return error.MissingSample;
    const checked_stale = checked_received.handle;
    checked_received.release();
    try std.testing.expectError(error.StaleHandle, checked.arena.validate(checked_stale));
}

test "topic: fan-out delivers every sample to every subscriber" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout",
        .block_size = 256,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 3,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.fanout);

    var sub_a = try topic.subscribe();
    defer sub_a.deinit();
    var sub_b = try topic.subscribe();
    defer sub_b.deinit();
    var sub_c = try topic.subscribe();
    defer sub_c.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 5) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    const subs = [_]*Subscriber{ &sub_a, &sub_b, &sub_c };
    for (subs) |sub| {
        var expected: u8 = 0;
        while (expected < 5) : (expected += 1) {
            var received = (try sub.take()) orelse return error.MissingSample;
            try std.testing.expectEqual(expected, received.payload[0]);
            received.release();
        }
    }
    try std.testing.expectEqual(@as(u64, 16), topic.stats().free_blocks);
}

test "topic: fan-out slow subscriber drops oldest without affecting others" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-slow",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 2,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_oldest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var slow = try topic.subscribe();
    defer slow.deinit();
    var fast = try topic.subscribe();
    defer fast.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 4) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    // Both rings hold only the last two samples.
    var expected: u8 = 2;
    while (expected < 4) : (expected += 1) {
        var a = (try slow.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(expected, a.payload[0]);
        a.release();
        var b = (try fast.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(expected, b.payload[0]);
        b.release();
    }
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
}

test "topic: fan-out detach releases queued samples and frees the slot" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-detach",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var leaving = try topic.subscribe();
    var staying = try topic.subscribe();
    defer staying.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 3) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    leaving.deinit();
    // The leaving subscriber's three queued references are released.
    try std.testing.expectEqual(@as(u64, 5), topic.stats().free_blocks);

    value = 0;
    while (value < 3) : (value += 1) {
        var received = (try staying.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);

    // The freed slot can be claimed again.
    var replacement = try topic.subscribe();
    replacement.deinit();
}

test "topic: fan-out late joiner replays history" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-history",
        .block_size = 128,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .history_depth = 4,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var early = try topic.subscribe();
    defer early.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 6) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    var late = try topic.subscribe();
    defer late.deinit();
    value = 2;
    while (value < 6) : (value += 1) {
        var received = (try late.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }
    try std.testing.expectEqual(@as(?Received, null), try late.take());

    value = 0;
    while (value < 6) : (value += 1) {
        var received = (try early.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }
    // The four history slots still own references until they are overwritten.
    try std.testing.expectEqual(@as(u64, 12), topic.stats().free_blocks);
}

test "topic: fan-out reaps a dead subscriber" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-reap",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var dead = try topic.subscribe();
    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 2) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    const slot = &topic.segment.subscriberSlots()[dead.slot_index];
    slot.pid = 999_999_999;
    try std.testing.expectEqual(@as(usize, 1), topic.reapDeadSubscribers());
    try std.testing.expectEqual(abi.subscriber_free, slot.state.load(.acquire));
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
    dead.deinit();
}

test "topic: reclaimIfStale resets a dead owner's topic" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-stale-owner",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    try std.testing.expect(!topic.reclaimIfStale());
    topic.header.owner_pid = 999_999_999;
    try std.testing.expect(topic.reclaimIfStale());
    try std.testing.expectEqual(@as(u64, 8), topic.header.free_count.load(.acquire));
}

test "topic: user header and payload alignment round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-user-header",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .user_header_bytes = 16,
        .payload_alignment = 64,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expectEqual(@as(u64, 128), topic.arena.payload_offset);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loan = try publisher.loan();
    @memcpy(loan.userHeader()[0..4], "hdr!");
    @memcpy(loan.payload[0..4], "data");
    try loan.setLength(4);
    try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));

    var received = (try subscriber.take()) orelse return error.MissingSample;
    defer received.release();
    try std.testing.expectEqual(@as(usize, 16), received.userHeader().len);
    try std.testing.expectEqualStrings("hdr!", received.userHeader()[0..4]);
    try std.testing.expectEqualStrings("data", received.payload);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(received.payload.ptr) % 64);
}

test "topic: compact fan-out rings deliver to every subscriber" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-compact",
        .block_size = 256,
        .block_count = 16,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.fanout);
    try std.testing.expect(topic.compact_ring);

    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 6) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    for ([_]*Subscriber{ &first, &second }) |sub| {
        value = 0;
        while (value < 6) : (value += 1) {
            var received = (try sub.take()) orelse return error.MissingSample;
            try std.testing.expectEqual(value, received.payload[0]);
            received.release();
        }
    }
    try std.testing.expectEqual(@as(u64, 16), topic.stats().free_blocks);
}

test "topic: compact fan-out batch delivers every sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-batch",
        .block_size = 128,
        .block_count = 32,
        .ring_capacity = 16,
        .spsc = true,
        .track_stats = false,
        .max_subscribers = 3,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);

    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();
    var third = try topic.subscribe();
    defer third.deinit();

    var publisher = topic.publisher();
    var loans: [20]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 20);
    try std.testing.expectEqual(@as(usize, 20), count);
    for (loans[0..count], 0..) |*loan, index| {
        loan.payload[0] = @intCast(index);
    }
    try std.testing.expectEqual(@as(usize, 20), try publisher.publishBatchTrusted(loans[0..count]));

    for ([_]*Subscriber{ &first, &second, &third }) |sub| {
        var batch: [20]Received = undefined;
        const taken = try sub.takeBatch(&batch);
        try std.testing.expectEqual(@as(usize, 20), taken);
        for (batch[0..taken], 0..) |received, index| {
            try std.testing.expectEqual(@as(u8, @intCast(index)), received.payload[0]);
        }
        Received.releaseBatch(batch[0..taken]);
    }
}

test "topic: compact fan-out publishBatch validates non-trusted loans" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-batch-untrusted",
        .block_size = 128,
        .block_count = 32,
        .ring_capacity = 16,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);

    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();

    var publisher = topic.publisher();
    var loans: [8]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 8);
    try std.testing.expectEqual(@as(usize, 8), count);

    // An oversized first loan fails validation before any block is mutated,
    // and the per-loan fallback reports the same error.
    loans[0].handle.length = topic.arena.payloadCapacity() + 1;
    try std.testing.expectError(error.PayloadTooLarge, publisher.publishBatch(loans[0..count]));
    // Restore the length so cancel can validate the handle again.
    loans[0].handle.length = 0;
    for (loans[0..count]) |*loan| publisher.cancel(loan);

    // A valid batch publishes every sample to every subscriber and counts
    // each block once in the statistics.
    const fresh = try publisher.loanBatchSized(&loans, 8);
    try std.testing.expectEqual(@as(usize, 8), fresh);
    for (loans[0..fresh], 0..) |*loan, index| loan.payload[0] = @intCast(index);
    try std.testing.expectEqual(@as(usize, 8), try publisher.publishBatch(loans[0..fresh]));
    try std.testing.expectEqual(@as(u64, 8), topic.stats().published_total);

    for ([_]*Subscriber{ &first, &second }) |sub| {
        var batch: [8]Received = undefined;
        const taken = try sub.takeBatch(&batch);
        try std.testing.expectEqual(@as(usize, 8), taken);
        for (batch[0..taken], 0..) |received, index| {
            try std.testing.expectEqual(@as(u8, @intCast(index)), received.payload[0]);
        }
        Received.releaseBatch(batch[0..taken]);
    }
    try std.testing.expectEqual(@as(u64, 32), topic.stats().free_blocks);
}
