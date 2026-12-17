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
const borrower_mod = @import("borrower.zig");
const direct_runtime = @import("direct_runtime.zig");
const subscription_mod = @import("subscription.zig");
const operation = @import("operation.zig");
const fanout_ownership = @import("fanout_ownership.zig");

/// Maximum number of samples moved by one batched publish/take call.
const max_batch = 128;

const waitword = @import("../ipc/waitword.zig");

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
    /// Complete mmap budget; also honored by filesystem registry attach.
    max_mapping_bytes: u64 = std.math.maxInt(u64),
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
    /// Canonical ownership for fan-out queued/taken references and direct
    /// single-block handoff. Other single-queue paths retain their ABI mode.
    recover_borrowers: bool = true,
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
    /// Optional process-local mapping lease, used by generation managers.
    /// It has no effect on the shared block's ownership or ABI.
    mapping_pinned: bool = false,
    /// Block header for block-backed samples; lets release skip validation.
    block: ?*abi.BlockHeader = null,
    token: ?*borrower_mod.Token = null,
    direct_token: ?*direct_runtime.Token = null,

    /// Retain a view under its canonical subscriber reference.
    pub fn retain(self: *const Received) Error!Received {
        if (self.released or self.kind == .inline_payload) return error.InvalidState;
        if (self.direct_token) |token| {
            try token.retain(self.handle);
        } else if (self.token) |token| {
            try token.retain(self.handle);
        } else {
            try self.topic.arena.retain(self.handle);
        }
        var view = self.*;
        view.released = false;
        if (view.mapping_pinned) view.topic.pinMapping();
        return view;
    }

    /// Pin this sample's original mapping before handing it to an owner
    /// that can outlive generation migration. Repeated pinning is a no-op.
    pub fn pinMapping(self: *Received) void {
        std.debug.assert(!self.released);
        if (self.mapping_pinned) return;
        self.topic.pinMapping();
        self.mapping_pinned = true;
    }

    fn unpinMapping(self: *Received) void {
        if (!self.mapping_pinned) return;
        self.mapping_pinned = false;
        self.topic.unpinMapping();
    }

    /// Release the sample. Inline samples are copied into the subscriber's
    /// scratch buffer and need no block release.
    pub fn release(self: *Received) void {
        if (self.released) return;
        self.released = true;
        // Reclaim may unmap the topic as soon as this decrement reaches zero.
        // Finish all native reference/free-list work before dropping the pin.
        defer self.unpinMapping();
        if (self.kind == .inline_payload) return;
        if (self.direct_token) |token| {
            token.release(self.handle);
            return;
        }
        if (self.token) |token| {
            token.release(self.handle);
            return;
        }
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
        defer for (samples) |*sample| {
            if (sample.released) sample.unpinMapping();
        };
        const topic = samples[0].topic;
        if (topic.arena.recoverable or topic.arena.recover_direct) {
            for (samples) |*sample| sample.release();
            return;
        }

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
                if (topic.arena.releaseFlatBlockEntry(block)) |entry| {
                    entries[count] = entry;
                    count += 1;
                }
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
    borrower_count: std.atomic.Value(usize) = .init(0),
    /// Process-local leases only; a manager must exclude new leases before
    /// using zero as permission to deinit a retired mapping.
    mapping_pins: std.atomic.Value(usize) = .init(0),
    implicit_borrower: ?*borrower_mod.Borrower = null,
    implicit_direct: ?*direct_runtime.Token = null,
    implicit_mutex: std.atomic.Mutex = .unlocked,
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
    /// Pollable wakeup. Present for topics created in this process and for
    /// attached topics that adopted a peer wake fd via `attachWithWakeFds`.
    /// Shared topics without a passed wake fd fall back to the futex word.
    wake_event: ?wakeup.EventFd = null,
    /// True when `wake_event` was adopted from (or exported to) a peer over
    /// UDS, so local waiters may poll it even after the topic is shared.
    wake_shared: bool = false,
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
        topic.borrower_count = .init(0);
        topic.mapping_pins = .init(0);
        topic.implicit_borrower = null;
        topic.implicit_direct = null;
        topic.implicit_mutex = .unlocked;
        topic.wake_event = null;
        topic.wake_shared = false;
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
            .max_mapping_bytes = config.max_mapping_bytes,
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
            .recover_borrowers = fanout and config.recover_borrowers,
            .recover_direct = direct and config.recover_borrowers,
            .subscriber_overflow = @intFromEnum(config.subscriber_overflow),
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

    /// Bounded attach for callers that retain the descriptor on any error.
    pub fn attachBounded(allocator: std.mem.Allocator, fd: std.posix.fd_t, qos: qos_mod.Qos, max_mapping_bytes: u64) Error!*Topic {
        var segment = try Segment.attachBounded(fd, max_mapping_bytes);
        segment.owns_fd = false;
        const topic = try attachFromSegment(allocator, segment, qos);
        topic.segment.owns_fd = true;
        return topic;
    }

    /// Attach to a named POSIX shared-memory segment.
    pub fn attachNamed(allocator: std.mem.Allocator, shm_name: []const u8, qos: qos_mod.Qos) Error!*Topic {
        return attachNamedBounded(allocator, shm_name, qos, std.math.maxInt(u64));
    }

    pub fn attachNamedBounded(allocator: std.mem.Allocator, shm_name: []const u8, qos: qos_mod.Qos, max_mapping_bytes: u64) Error!*Topic {
        const segment = try Segment.attachNamedBounded(shm_name, max_mapping_bytes);
        return attachFromSegment(allocator, segment, qos);
    }

    fn attachFromSegment(allocator: std.mem.Allocator, segment_in: Segment, qos: qos_mod.Qos) Error!*Topic {
        var segment = segment_in;
        errdefer segment.deinit();
        try qos.validate();
        const topic = try allocator.create(Topic);
        errdefer allocator.destroy(topic);

        topic.* = undefined;
        topic.allocator = allocator;
        topic.borrower_count = .init(0);
        topic.mapping_pins = .init(0);
        topic.implicit_borrower = null;
        topic.implicit_direct = null;
        topic.implicit_mutex = .unlocked;
        topic.wake_event = null;
        topic.wake_shared = false;
        topic.segment = segment;
        topic.header = topic.segment.header;
        topic.direct = topic.header.flags & abi.Flags.direct != 0;
        topic.cached_ring = topic.header.flags & abi.Flags.cached_ring != 0;
        topic.compact_ring = topic.header.flags & abi.Flags.compact_ring != 0;
        topic.fanout = topic.header.flags & abi.Flags.fanout != 0;
        topic.max_subscribers = topic.header.max_subscribers;
        topic.subscriber_overflow = std.enums.fromInt(
            qos_mod.OverflowPolicy,
            topic.header.subscriber_overflow,
        ) orelse .drop_oldest;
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
        const wake_fds = [_]std.posix.fd_t{wake_fd};
        return attachWithWakeFds(allocator, fd, &wake_fds, qos);
    }

    /// Attach to a segment and adopt the peer's wake descriptor(s) received
    /// over UDS: one eventfd on Linux, or a read/write pipe pair on macOS.
    /// The topic takes ownership of `fd` and `wake_fds` on success.
    pub fn attachWithWakeFds(
        allocator: std.mem.Allocator,
        fd: std.posix.fd_t,
        wake_fds: []const std.posix.fd_t,
        qos: qos_mod.Qos,
    ) Error!*Topic {
        const topic = try attach(allocator, fd, qos);
        errdefer topic.deinit();
        if (builtin.os.tag == .linux) {
            if (wake_fds.len != 1) return error.InvalidWakeFds;
            topic.wake_event = .{ .fd = wake_fds[0], .write_fd = wake_fds[0] };
        } else if (builtin.os.tag == .macos) {
            if (wake_fds.len != 2) return error.InvalidWakeFds;
            topic.wake_event = .{ .fd = wake_fds[0], .write_fd = wake_fds[1] };
        } else {
            return error.UnsupportedPlatform;
        }
        topic.wake_shared = true;
        return topic;
    }

    pub fn pinMapping(self: *Topic) void {
        _ = self.mapping_pins.fetchAdd(1, .monotonic);
    }

    pub fn unpinMapping(self: *Topic) void {
        const previous = self.mapping_pins.fetchSub(1, .release);
        std.debug.assert(previous != 0);
    }

    pub fn deinit(self: *Topic) void {
        if (self.implicit_direct) |token| {
            self.implicit_direct = null;
            token.close();
        }
        std.debug.assert(self.mapping_pins.load(.acquire) == 0);
        if (self.implicit_borrower) |borrower| {
            self.implicit_borrower = null;
            borrower.close();
        }
        std.debug.assert(self.borrower_count.load(.acquire) == 0);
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
        if (self.arena.recover_direct) {
            if (self.implicit_direct == null) self.implicit_direct = direct_runtime.Token.create(self) catch return .{ .topic = self, .ring = self.ring };
            const token = self.implicit_direct.?;
            return .{ .topic = self, .ring = self.ring, .direct_token = token, .owns_direct_token = false, .slot_index = 0, .slot_generation = token.actor.generation };
        }
        return .{ .topic = self, .ring = self.ring };
    }

    /// Bind a `Ring` to one fan-out subscriber slot.
    pub fn ringForSlot(self: *Topic, slot_index: u32) Ring {
        const slot = &self.segment.subscriberSlots()[slot_index];
        var ring = Ring.initAt(
            &self.segment,
            &slot.ring_head,
            &slot.ring_tail,
            self.segment.ringSlotsAt(slot_index),
            self.header.ring_capacity,
            self.header.flags & abi.Flags.spsc != 0,
            self.compact_ring,
        ) catch unreachable;
        // A fan-out slot ring has exactly one consumer (the slot owner), so
        // the consumer tail does not need the MPMC compare-exchange - except
        // under drop-oldest, where the publisher evicts by popping the ring
        // and therefore also advances the tail.
        ring.single_consumer = self.subscriber_overflow != .drop_oldest;
        return ring;
    }

    /// Claim a subscriber slot. On a fan-out topic every subscriber owns an
    /// independent ring and receives every published sample. The caller must
    /// call `Subscriber.deinit` when done so the slot can be reused.
    pub fn subscribe(self: *Topic) Error!Subscriber {
        if (@import("generation.zig").exhausted(self.header)) return error.GenerationExhausted;
        if (self.arena.recover_direct) {
            const token = direct_runtime.Token.create(self) catch |err| switch (err) {
                error.TooManySubscribers => return error.TooManySubscribers,
                error.OutOfMemory => return error.OutOfMemory,
                error.GenerationExhausted => return error.GenerationExhausted,
                else => return error.InvalidState,
            };
            return .{ .topic = self, .ring = self.ring, .direct_token = token, .slot_index = 0, .slot_generation = token.actor.generation };
        }
        return subscription_mod.subscribe(self);
    }

    pub fn lockRetention(self: *Topic) void {
        subscription_mod.lockRetention(self);
    }

    pub fn unlockRetention(self: *Topic) void {
        subscription_mod.unlockRetention(self);
    }

    pub fn detachRecoverableSubscriber(self: *Topic, index: u32, generation: u32) void {
        subscription_mod.detachRecoverableSubscriber(self, index, generation);
    }

    pub fn completeSubscriberDetach(self: *Topic, index: u32, generation: u32) void {
        subscription_mod.completeSubscriberDetach(self, index, generation);
    }

    pub fn reapDeadSubscribers(self: *Topic) usize {
        if (self.arena.recover_direct) return direct_runtime.recover(&self.segment) catch 0;
        return subscription_mod.reapDeadSubscribers(self);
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

    /// Pollable wakeup fd. Present for topics created in-process and for
    /// attached topics that adopted a peer wake fd over UDS.
    pub fn wakeFd(self: *const Topic) ?std.posix.fd_t {
        if (self.wake_event) |event| return event.fd;
        return null;
    }

    /// Return the wake descriptor(s) a peer needs to signal this topic: one
    /// eventfd on Linux, or the read and write pipe ends on macOS. Transfer
    /// them over UDS `SCM_RIGHTS` and attach with `attachWithWakeFds`.
    pub fn exportWakeFds(self: *const Topic, out: *[2]std.posix.fd_t) ?usize {
        const wake = self.wake_event orelse return null;
        out[0] = wake.fd;
        if (builtin.os.tag == .linux or wake.write_fd == wake.fd or wake.write_fd < 0) return 1;
        out[1] = wake.write_fd;
        return 2;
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
        if (self.wake_event != null and (!self.isShared() or self.wake_shared)) {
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

    /// Publish a wake notification without enqueueing a sample. The sequence
    /// always advances so a waiter that sampled the old value before checking
    /// its queues cannot miss the notification; the futex syscall is skipped
    /// when nobody is waiting. Cross-process waiters use `waitWake`.
    pub fn notifyWaiters(self: *Topic) void {
        // The publish store precedes this call. If the first load sees no
        // waiter, a registration that lands afterwards is followed by a
        // queue recheck (takeBlocking/checked waitWake), so a second load is
        // enough to catch a waiter that registered during the store.
        if (self.header.waiters.load(.acquire) == 0 and
            self.header.waiters.load(.acquire) == 0) return;
        _ = self.header.wake_seq.fetchAdd(1, .release);
        waitword.wake32(&self.header.wake_seq.raw, std.math.maxInt(u32));
    }

    /// True when a thread or process is blocked in `waitWake`/`waitEvent`.
    pub fn hasWaiters(self: *const Topic) bool {
        return self.header.waiters.load(.acquire) != 0;
    }

    /// Wait until the wake sequence changes from `observed`, using the shared
    /// futex word on both local and attached topics. `notifyWaiters` pairs
    /// with this call; capture `observed` before checking the data queues and
    /// recheck after registering to avoid a lost wakeup.
    pub fn waitWake(self: *Topic, observed: u32, timeout_ns: ?u64) void {
        self.waitForWake(observed, timeout_ns);
    }

    /// Wait with a waiter already registered by the caller (see
    /// `registerWaiter`). The caller must recheck its data after registering
    /// and before calling this, matching `notifyWaiters`'s no-waiter skip.
    pub fn waitForWakeRegistered(self: *const Topic, observed: u32, timeout_ns: ?u64) void {
        waitword.wait32(&self.header.wake_seq.raw, observed, timeout_ns);
    }

    /// Register this thread as a wake waiter. Pair with `unregisterWaiter`.
    pub fn registerWaiter(self: *Topic) void {
        _ = self.header.waiters.fetchAdd(abi.remote_waiter_increment, .acq_rel);
    }

    pub fn unregisterWaiter(self: *Topic) void {
        _ = self.header.waiters.fetchSub(abi.remote_waiter_increment, .acq_rel);
    }

    fn wakeSubscribers(self: *Topic) void {
        const header = self.header;

        // Fast path: no blocked subscribers, so no syscall and no need to
        // touch the shared flag. The waiter load comes first so a publish
        // with no waiters pays one shared load instead of two.
        const waiters = header.waiters.load(.acquire);
        if (waiters == 0) return;
        const shared = self.isShared();
        const local_waiters = waiters & abi.local_waiter_mask;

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
        waitword.wake32(&header.wake_seq.raw, std.math.maxInt(u32));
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
    fn takeLatchedWithBorrower(self: *Topic, borrower: *borrower_mod.Borrower) Error!?Received {
        var operation_guard = try operation.enter(&self.segment);
        defer operation_guard.deinit();
        try borrower.beginTake();
        defer borrower.endTake();
        self.lockRetention();
        defer self.unlockRetention();
        const handle: abi.MessageHandle = .{
            .segment_id = self.segmentId(),
            .offset = self.header.latched_offset.load(.acquire),
            .generation = self.header.latched_generation.load(.acquire),
            .length = self.header.latched_length.load(.acquire),
        };
        if (handle.offset == 0) return null;
        const block = self.arena.validate(handle) catch return null;
        const token = try borrower.acquire(handle, block, false);
        return .{
            .topic = self,
            .handle = handle,
            .payload = self.arena.payloadAtConst(handle.offset, handle.length),
            .kind = .data,
            .flags = 0,
            .timestamp_ns = 0,
            .block = block,
            .token = token,
        };
    }

    pub fn takeLatched(self: *Topic) Error!?Received {
        if (self.arena.recoverable) {
            while (!self.implicit_mutex.tryLock()) std.atomic.spinLoopHint();
            defer self.implicit_mutex.unlock();
            if (self.implicit_borrower == null) {
                const endpoint = try self.subscribe();
                self.implicit_borrower = endpoint.borrower;
            }
            return self.takeLatchedWithBorrower(self.implicit_borrower.?);
        }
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

    fn acquireLatchLock(header: *abi.SegmentHeader) void {
        var spin: usize = 0;
        while (header.latch_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            spin += 1;
            if (spin & 0x3ff == 0) {
                platform.yieldNow();
            } else {
                std.atomic.spinLoopHint();
            }
        }
    }

    /// Release the transient-local latch and clear it.
    pub fn clearLatch(self: *Topic) void {
        var operation_guard = operation.enter(&self.segment) catch unreachable;
        defer operation_guard.deinit();
        const header = self.header;
        if (self.arena.recoverable) self.lockRetention() else acquireLatchLock(header);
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

    pub fn needsTimestamp(self: *const Topic) bool {
        return qosNeedsTimestamp(self.qos);
    }

    pub fn notePublished(self: *Topic, handle: ?abi.MessageHandle, timestamp_ns: u64) void {
        // Hot path: no timestamp bookkeeping and no latch. Keeping this
        // function tiny avoids spilling the handle and registers for the
        // cold timestamp/transient-local branches on every publish.
        if (timestamp_ns != 0 or self.qos.durability == .transient_local) {
            return self.notePublishedSlow(handle, timestamp_ns);
        }
        self.wakeSubscribers();
    }

    fn notePublishedSlow(self: *Topic, handle: ?abi.MessageHandle, timestamp_ns: u64) void {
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
        if (self.arena.recoverable) self.lockRetention() else acquireLatchLock(header);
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

    pub fn refreshSlotSnapshot(self: *Publisher) void {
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
        self.slot_snapshot_word = topic.header.membership_epoch.load(.acquire);
        @memset(self.fanout_cache_valid[0..], false);
    }

    /// Push one handle into a compact fan-out ring without a per-slot
    /// sequence word. Returns false when the subscriber ring is full.
    pub fn pushFanoutCompact(self: *Publisher, slot_index: u32, ring_in: Ring, handle: abi.MessageHandle) bool {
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

    pub fn recordHistory(self: *Publisher, handle: abi.MessageHandle) void {
        const topic = self.topic;
        const depth = topic.header.history_depth;
        if (depth == 0) return;
        if (topic.arena.recoverable) topic.lockRetention();
        defer if (topic.arena.recoverable) topic.unlockRetention();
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
    pub fn validateFanoutBatch(self: *Publisher, loans: []Loan, count: usize) Error!void {
        const topic = self.topic;
        const capacity = topic.arena.payloadCapacity();
        var index: usize = 0;
        while (index < count) : (index += 1) {
            const pending = &loans[index];
            if (pending.state != .loaned) return error.InvalidState;
            if (pending.handle.length > capacity) return error.PayloadTooLarge;
            const block = if (pending.block) |block| block else topic.arena.validate(pending.handle) catch return error.InvalidState;
            if (topic.arena.check_state and
                topic.arena.loadState(block) != @intFromEnum(abi.BlockState.loaned))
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
        if (self.topic.arena.recoverable) return fanout_ownership.publishBatch(self, loans, timestamp_ns, trusted);
        const topic = self.topic;
        const header = topic.header;
        if (header.membership_epoch.load(.acquire) != self.slot_snapshot_word) {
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
        // Pin every snapshot slot for the whole batch. The detacher flips the
        // state and waits for `inflight` to reach zero before draining, so a
        // batch write cannot land after the drain.
        var guarded: usize = 0;
        defer {
            for (self.slot_snapshot[0..guarded]) |slot_index| {
                _ = topic.segment.subscriberSlots()[slot_index].inflight.fetchSub(1, .release);
            }
        }
        // The batch path assumes every snapshot slot is still active; a
        // membership change falls back to the per-loan path.
        for (self.slot_snapshot[0..active]) |slot_index| {
            const slot = &topic.segment.subscriberSlots()[slot_index];
            _ = slot.inflight.fetchAdd(1, .acq_rel);
            guarded += 1;
            if (slot.state.load(.acquire) != abi.subscriber_active) {
                return error.InvalidState;
            }
        }

        var max_count: usize = @min(loans.len, max_batch);
        for (self.slot_snapshot[0..active]) |slot_index| {
            var ring = topic.ringForSlot(slot_index);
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

        if (topic.compact_ring) {
            for (self.slot_snapshot[0..active]) |slot_index| {
                var ring = topic.ringForSlot(slot_index);
                const pos = ring.head.load(.monotonic);
                var index: usize = 0;
                while (index < max_count) : (index += 1) {
                    ring.writeCompactHandle(pos + index, loans[index].handle);
                }
                ring.head.store(pos + max_count, .release);
            }
        } else {
            // Generic SPSC fan-out rings: reserve the whole batch with one
            // head store per subscriber. Capacity was checked above, and a
            // single producer cannot lose the reservation race.
            var handles: [max_batch]abi.MessageHandle = undefined;
            for (loans[0..max_count], 0..) |pending, index| handles[index] = pending.handle;
            const write_timestamp = topic.needsTimestamp();
            const clear_metadata = topic.inline_max_bytes != 0;
            for (self.slot_snapshot[0..active]) |slot_index| {
                var ring = topic.ringForSlot(slot_index);
                const pushed = ring.tryPushBlockBatch(
                    handles[0..max_count],
                    timestamp_ns,
                    clear_metadata,
                    write_timestamp,
                );
                std.debug.assert(pushed == max_count);
            }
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
        if (header.membership_epoch.load(.acquire) != self.slot_snapshot_word) {
            self.refreshSlotSnapshot();
        }

        const is_block = entry.kind != .inline_payload;
        if (is_block and topic.arena.recoverable) return fanout_ownership.publish(self, sample, entry);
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
            // Register as an in-flight publisher before re-checking the state.
            // A detacher flips the state and then waits for this count to hit
            // zero, so a push cannot land after it drains the ring.
            _ = slot.inflight.fetchAdd(1, .acq_rel);
            if (slot.state.load(.acquire) != abi.subscriber_active) {
                _ = slot.inflight.fetchSub(1, .release);
                continue;
            }
            defer _ = slot.inflight.fetchSub(1, .release);
            var ring = topic.ringForSlot(slot_index);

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
        if (sample.topic != self.topic) return;
        if (self.topic.direct) {
            if (sample.block) |block| {
                self.topic.arena.cancelDirect(block, sample.handle) catch {};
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
        var operation_guard = try operation.enter(&self.topic.segment);
        defer operation_guard.deinit();
        if (sample.state != .loaned) return error.InvalidState;
        if (sample.topic != self.topic) return error.InvalidState;
        if (sample.handle.length > self.topic.arena.payloadCapacity()) return error.PayloadTooLarge;

        const timestamp_ns: u64 = if (self.topic.needsTimestamp()) platform.monotonicNanos() else 0;

        // Direct handoff: the block is the queue, so there is no ring push and
        // no overflow outcome.
        if (self.topic.direct) {
            const block = sample.block orelse return error.InvalidState;
            try self.topic.arena.publishDirect(block, sample.handle);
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
            self.topic.arena.loadState(block) != @intFromEnum(abi.BlockState.loaned)) return error.InvalidState;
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
            if (self.topic.ring.spsc) {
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
        var operation_guard = try operation.enter(&self.topic.segment);
        defer operation_guard.deinit();
        if (loans.len == 0) return 0;
        if (self.topic.direct) {
            // A direct topic has one outstanding loan, so its batch path
            // must use the same ownership checks and block handoff.
            var count: usize = 0;
            for (loans) |*pending| {
                const result = try self.publish(pending);
                if (result != .published) break;
                count += 1;
            }
            return count;
        }

        // Fan-out pushes each sample into every subscriber ring. SPSC fan-out
        // with no eviction can push a whole batch to every subscriber with one
        // head store (compact) or one reservation (non-compact) per
        // subscriber; other configurations fall back to per-loan publish.
        // Transient-local topics keep the per-loan path because every sample
        // needs its own latched reference.
        if (self.topic.fanout) {
            if (self.topic.ring.spsc and
                self.topic.qos.history == .keep_all and
                self.topic.qos.overflow == .block and
                self.topic.qos.reliability == .reliable and
                self.topic.qos.durability != .transient_local and
                self.topic.subscriber_overflow != .drop_oldest and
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
        var operation_guard = try operation.enter(&self.topic.segment);
        defer operation_guard.deinit();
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
        var operation_guard = try operation.enter(&self.topic.segment);
        defer operation_guard.deinit();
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
    borrower: ?*borrower_mod.Borrower = null,
    direct_token: ?*direct_runtime.Token = null,
    owns_direct_token: bool = true,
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
        if (self.direct_token) |token| {
            if (self.owns_direct_token) {
                self.direct_token = null;
                token.close();
            }
            return;
        }
        if (self.borrower) |borrower| {
            self.borrower = null;
            borrower.close();
            return;
        }
        if (!self.fanout) return;
        const slots = self.topic.segment.subscriberSlots();
        const slot = &slots[self.slot_index];
        if (slot.generation.load(.acquire) != self.slot_generation) return;
        // Stop new deliveries first, then wait for publishers that already
        // observed the active state. Draining before this wait would let a
        // concurrent publisher push after the drain and leak its reference.
        if (slot.state.cmpxchgStrong(abi.subscriber_active, abi.subscriber_detaching, .acq_rel, .acquire) != null) {
            return;
        }
        while (slot.inflight.load(.acquire) != 0) std.atomic.spinLoopHint();
        while (self.ring.tryPop()) |entry| {
            if (entry.kind != .inline_payload) self.topic.arena.release(entry.handle) catch {};
        }
        const generation = @import("generation.zig").next(self.slot_generation) catch {
            _ = self.topic.header.subscriber_count.fetchSub(1, .acq_rel);
            @import("generation.zig").retireSlot(self.topic.header, slot);
            return;
        };
        slot.generation.store(generation, .release);
        slot.pid = 0;
        slot.state.store(abi.subscriber_free, .release);
        _ = self.topic.header.subscriber_count.fetchSub(1, .acq_rel);
        _ = self.topic.header.membership_epoch.fetchAdd(1, .acq_rel);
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
    pub inline fn take(self: *Subscriber) Error!?Received {
        // Keep the single-block path out of the generic ring/retention frame.
        // Its live slot and local token provide ownership without operation
        // counters, ring scratch buffers or free-list maintenance.
        if (self.direct_token) |token| return token.receive();
        return self.takeAt(0);
    }

    fn takeAt(self: *Subscriber, inline_index: usize) Error!?Received {
        var operation_guard = try operation.enter(&self.topic.segment);
        defer operation_guard.deinit();
        const borrower_guard = self.borrower;
        if (borrower_guard) |borrower| try borrower.beginTake();
        defer if (borrower_guard) |borrower| borrower.endTake();
        self.heartbeat();
        if (self.topic.direct) {
            if (self.topic.arena.recover_direct) {
                const token = self.direct_token orelse return error.TooManySubscribers;
                return token.receive();
            }
            return self.takeDirect();
        }

        while (true) {
            const entry = self.popEntry() orelse return null;

            if (entry.kind == .inline_payload) {
                if (entry.length > abi.inline_payload_capacity) return error.NotPublished;
                self.inline_entries[inline_index] = entry;
                return .{
                    .topic = self.topic,
                    .handle = .{},
                    .payload = self.inline_entries[inline_index].inline_bytes[0..entry.length],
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
                self.topic.arena.loadState(block) != @intFromEnum(abi.BlockState.published))
            {
                _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                return error.NotPublished;
            }

            if (self.topic.qos.lifespan_ns) |lifespan| {
                const now = platform.monotonicNanos();
                if (now > entry.timestamp_ns and now - entry.timestamp_ns > lifespan) {
                    if (self.borrower != null) fanout_ownership.releaseQueue(self.topic, self.slot_index, entry.handle) else self.topic.releaseEntry(&entry);
                    _ = self.topic.header.dropped_count.fetchAdd(1, .acq_rel);
                    continue;
                }
            }

            const token = if (self.borrower) |borrower| try borrower.acquire(entry.handle, block, true) else null;
            return .{
                .topic = self.topic,
                .token = token,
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
        // Claim the published block atomically: concurrent pollers (an
        // application thread and a wake thread) must not take the same
        // sample twice.
        if (block.state.cmpxchgStrong(
            @intFromEnum(abi.BlockState.published),
            @intFromEnum(abi.BlockState.taken),
            .acq_rel,
            .acquire,
        ) != null) return null;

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
        var operation_guard = try operation.enter(&self.topic.segment);
        defer operation_guard.deinit();
        if (self.borrower != null) {
            const limit = @min(out.len, max_batch);
            var count: usize = 0;
            while (count < limit) : (count += 1) {
                out[count] = (self.takeAt(count) catch |err| {
                    Received.releaseBatch(out[0..count]);
                    return err;
                }) orelse break;
            }
            return count;
        }
        self.heartbeat();
        if (self.topic.direct) {
            if (out.len == 0) return 0;
            if (try self.take()) |received| {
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
        // A fan-out subscriber owns `self.ring`; `topic.ring` is only the
        // legacy single-subscriber ring and may point at a different slot.
        const ring = &self.ring;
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
        // Fan-out subscribers must read their own ring, not the legacy ring.
        const ring = &self.ring;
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
        if (self.borrower) |borrower| return self.topic.takeLatchedWithBorrower(borrower);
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
        const local = topic.wake_event != null and (!topic.isShared() or topic.wake_shared);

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
        // Read-only direct probes are much cheaper than ring/CAS probes.
        // Amortize a clock read over a larger direct chunk, preserving a
        // bounded opportunity for the peer's cache-line handoff to complete.
        const clock_mask: usize = if (self.direct_token != null) 0x7f else 0x3f;
        while (true) {
            if (try self.take()) |received| return received;
            spins += 1;
            if (spins & clock_mask == 0) {
                const now = platform.epochNanos();
                // The first tick establishes the timed interval. A second
                // clock read on that same tick adds no useful information
                // and prematurely parks fast read-only direct probes.
                if (start == 0) {
                    start = now;
                } else if (now -% start >= spin_ns) break;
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
