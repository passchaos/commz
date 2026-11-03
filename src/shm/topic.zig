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
const Segment = @import("segment.zig").Segment;
const segment_mod = @import("segment.zig");
const allocator_mod = @import("allocator.zig");
const ring_mod = @import("ring.zig");
const Arena = allocator_mod.Arena;
const Ring = ring_mod.Ring;
const RingEntry = ring_mod.Entry;

pub const Error = error{
    InvalidState,
    PayloadTooLarge,
    NotPublished,
    QueueFull,
    DeadlineMissed,
    InvalidDepth,
    InvalidDeadline,
    InvalidLifespan,
    InvalidLivelinessLease,
} || allocator_mod.Error || ring_mod.Error || segment_mod.Error;

pub const CreateConfig = struct {
    name: []const u8 = "commz.topic",
    segment_id: u32 = 0,
    block_size: u64 = 4096,
    block_count: u64 = 256,
    ring_capacity: u64 = 64,
    qos: qos_mod.Qos = .{},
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
};

pub const Received = struct {
    topic: *Topic,
    handle: abi.MessageHandle,
    payload: []const u8,
    kind: abi.MessageKind,
    flags: u32,
    timestamp_ns: u64,
    released: bool = false,

    pub fn release(self: *Received) void {
        if (self.released) return;
        self.released = true;
        self.topic.arena.release(self.handle) catch {};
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
    arena: Arena,
    ring: Ring,
    qos: qos_mod.Qos,

    /// Create a topic in a fresh memfd segment. The returned pointer is stable;
    /// endpoints keep a borrowed reference to it.
    pub fn create(allocator: std.mem.Allocator, config: CreateConfig) Error!*Topic {
        try config.qos.validate();

        const topic = try allocator.create(Topic);
        errdefer allocator.destroy(topic);

        topic.* = undefined;
        topic.allocator = allocator;
        topic.segment = try Segment.create(.{
            .name = config.name,
            .segment_id = config.segment_id,
            .block_size = config.block_size,
            .block_count = config.block_count,
            .ring_capacity = config.ring_capacity,
        });
        errdefer topic.segment.deinit();
        topic.arena = Arena.init(&topic.segment);
        topic.ring = try Ring.init(&topic.segment);
        topic.qos = config.qos;
        return topic;
    }

    /// Attach to a segment received over a control plane. The topic takes
    /// ownership of `fd` on success.
    pub fn attach(allocator: std.mem.Allocator, fd: std.posix.fd_t, qos: qos_mod.Qos) Error!*Topic {
        try qos.validate();

        const topic = try allocator.create(Topic);
        errdefer allocator.destroy(topic);

        topic.* = undefined;
        topic.allocator = allocator;
        topic.segment = try Segment.attach(fd);
        errdefer topic.segment.deinit();
        topic.arena = Arena.init(&topic.segment);
        topic.ring = try Ring.init(&topic.segment);
        topic.qos = qos;
        return topic;
    }

    pub fn deinit(self: *Topic) void {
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

    pub fn publisher(self: *Topic) Publisher {
        return .{ .topic = self };
    }

    pub fn subscriber(self: *Topic) Subscriber {
        return .{ .topic = self };
    }

    pub fn markStale(self: *Topic) void {
        self.segment.markStale();
    }

    /// Reset a crashed topic's queue and arena. Refuses when the owner is alive
    /// unless `force` is set.
    pub fn reclaim(self: *Topic, force: bool) segment_mod.Error!void {
        try self.segment.reclaim(force);
    }

    pub fn stats(self: *const Topic) Stats {
        const header = self.segment.header;
        return .{
            .segment_id = header.segment_id,
            .segment_generation = header.generation,
            .block_count = header.block_count,
            .block_size = header.block_size,
            .free_blocks = header.free_count.load(.acquire),
            .outstanding_blocks = header.loan_count.load(.acquire),
            .published_total = header.published_count.load(.acquire),
            .dropped_total = header.dropped_count.load(.acquire),
            .queued = self.ring.len(),
            .ring_capacity = header.ring_capacity,
        };
    }

    /// Refresh the liveliness timestamp for `manual_by_topic` style policies.
    pub fn heartbeat(self: *Topic) void {
        self.segment.header.liveliness_ns.store(platform.epochNanos(), .release);
    }

    pub fn livelinessAlive(self: *const Topic, lease_ns: u64) bool {
        const last = self.segment.header.liveliness_ns.load(.acquire);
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

    /// Current publish wake sequence. Load this before a failed `take` so a
    /// publish racing between the load and the wait is not missed.
    pub fn wakeSequence(self: *const Topic) u32 {
        return self.segment.header.wake_seq.load(.acquire);
    }

    /// Block until `wake_seq` changes or `timeout_ns` expires. The futex word
    /// lives in the shared segment, so this works across processes without
    /// passing an extra fd.
    fn waitForWake(self: *const Topic, observed: u32, timeout_ns: ?u64) void {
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
            @intFromPtr(&self.segment.header.wake_seq.raw),
            @as(u64, @intFromEnum(std.os.linux.FUTEX_COMMAND.WAIT)),
            observed,
            timeout_ptr,
            0,
            0,
        );
    }

    fn wakeSubscribers(self: *Topic) void {
        _ = self.segment.header.wake_seq.fetchAdd(1, .release);
        if (builtin.os.tag != .linux) return;
        _ = std.os.linux.syscall6(
            std.os.linux.SYS.futex,
            @intFromPtr(&self.segment.header.wake_seq.raw),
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
        const last = self.segment.header.last_publish_ns.load(.acquire);
        if (last == 0) return false;
        return now_ns > last and now_ns - last > deadline;
    }

    pub fn latchedHandle(self: *const Topic) ?abi.MessageHandle {
        const header = self.segment.header;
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
            .timestamp_ns = self.segment.header.last_publish_ns.load(.acquire),
        };
    }

    /// Release the transient-local latch and clear it.
    pub fn clearLatch(self: *Topic) void {
        const header = self.segment.header;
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

    fn notePublished(self: *Topic, handle: abi.MessageHandle, timestamp_ns: u64) void {
        self.segment.header.last_publish_ns.store(timestamp_ns, .release);
        if (self.qos.liveliness == .automatic) {
            self.segment.header.liveliness_ns.store(timestamp_ns, .release);
        }
        if (self.qos.durability == .transient_local) self.latch(handle);
        self.wakeSubscribers();
    }

    fn latch(self: *Topic, handle: abi.MessageHandle) void {
        const header = self.segment.header;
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

    pub fn loan(self: *Publisher) Error!Loan {
        const allocation = try self.topic.arena.alloc();
        return .{
            .topic = self.topic,
            .handle = allocation.handle,
            .payload = allocation.payload,
        };
    }

    pub fn cancel(self: *Publisher, sample: *Loan) void {
        if (sample.state != .loaned) return;
        self.topic.arena.cancel(sample.handle) catch {};
        sample.state = .cancelled;
    }

    /// Publish a loan. On `would_block` the loan remains valid and the caller
    /// must retry or cancel it.
    pub fn publish(self: *Publisher, sample: *Loan) Error!PublishResult {
        if (sample.state != .loaned) return error.InvalidState;
        if (sample.handle.length > self.topic.arena.payloadCapacity()) return error.PayloadTooLarge;

        const block = try self.topic.arena.validate(sample.handle);
        if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.loaned)) return error.InvalidState;
        try self.topic.arena.markPublished(sample.handle);

        const timestamp_ns: u64 = platform.epochNanos();
        return self.enqueue(sample, .{
            .handle = sample.handle,
            .kind = .data,
            .flags = 0,
            .timestamp_ns = timestamp_ns,
        });
    }

    fn enqueue(self: *Publisher, sample: *Loan, entry: RingEntry) Error!PublishResult {
        // `keep_last` is a bounded history, independent of ring capacity.
        var evicted = false;
        if (self.topic.qos.history == .keep_last) {
            while (self.topic.ring.len() >= self.topic.qos.depth) {
                const old = self.topic.ring.tryPop() orelse break;
                self.topic.arena.release(old.handle) catch {};
                _ = self.topic.segment.header.dropped_count.fetchAdd(1, .acq_rel);
                evicted = true;
            }
        }

        // Best-effort publishers never block; degrade a `block` policy to
        // `drop_newest` when the ring is genuinely full.
        const policy: qos_mod.OverflowPolicy = if (self.topic.qos.reliability == .best_effort and
            self.topic.qos.overflow == .block) .drop_newest else self.topic.qos.overflow;

        switch (policy) {
            .block => {
                self.topic.ring.tryPush(entry) catch |err| switch (err) {
                    error.Full => {
                        try self.topic.arena.revertPublished(sample.handle);
                        return .would_block;
                    },
                    else => return err,
                };
                sample.state = .published;
                self.topic.notePublished(sample.handle, entry.timestamp_ns);
                return if (evicted) .dropped_oldest else .published;
            },
            .drop_newest => {
                self.topic.ring.tryPush(entry) catch |err| switch (err) {
                    error.Full => {
                        self.topic.arena.release(sample.handle) catch {};
                        _ = self.topic.segment.header.dropped_count.fetchAdd(1, .acq_rel);
                        sample.state = .dropped;
                        return .dropped_newest;
                    },
                    else => return err,
                };
                sample.state = .published;
                self.topic.notePublished(sample.handle, entry.timestamp_ns);
                return if (evicted) .dropped_oldest else .published;
            },
            .drop_oldest => {
                var dropped = evicted;
                var spin: usize = 0;
                while (true) : (spin += 1) {
                    self.topic.ring.tryPush(entry) catch |err| switch (err) {
                        error.Full => {
                            if (self.topic.ring.tryPop()) |old| {
                                self.topic.arena.release(old.handle) catch {};
                                _ = self.topic.segment.header.dropped_count.fetchAdd(1, .acq_rel);
                                dropped = true;
                                continue;
                            }
                            // A concurrent consumer drained the ring; retry the
                            // push a bounded number of times before giving up.
                            if (spin > 64) {
                                try self.topic.arena.revertPublished(sample.handle);
                                return .would_block;
                            }
                            std.atomic.spinLoopHint();
                            continue;
                        },
                        else => return err,
                    };
                    sample.state = .published;
                    self.topic.notePublished(sample.handle, entry.timestamp_ns);
                    return if (dropped) .dropped_oldest else .published;
                }
            },
        }
    }

    /// Convenience helper for small payloads. Copies into a loan and publishes.
    pub fn publishSlice(self: *Publisher, bytes: []const u8) Error!PublishResult {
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
};

pub const Subscriber = struct {
    topic: *Topic,

    /// Take the next valid sample. Samples older than the QoS lifespan are
    /// released and counted as dropped. Returns null when the queue is empty.
    pub fn take(self: *Subscriber) Error!?Received {
        while (true) {
            const entry = self.topic.ring.tryPop() orelse return null;

            const block = self.topic.arena.validate(entry.handle) catch |err| {
                _ = self.topic.segment.header.dropped_count.fetchAdd(1, .acq_rel);
                return err;
            };
            if (block.state.load(.acquire) != @intFromEnum(abi.BlockState.published)) {
                _ = self.topic.segment.header.dropped_count.fetchAdd(1, .acq_rel);
                return error.NotPublished;
            }

            if (self.topic.qos.lifespan_ns) |lifespan| {
                const now = platform.epochNanos();
                if (now > entry.timestamp_ns and now - entry.timestamp_ns > lifespan) {
                    self.topic.arena.release(entry.handle) catch {};
                    _ = self.topic.segment.header.dropped_count.fetchAdd(1, .acq_rel);
                    continue;
                }
            }

            return .{
                .topic = self.topic,
                .handle = entry.handle,
                .payload = self.topic.arena.payloadAtConst(entry.handle.offset, entry.handle.length),
                .kind = entry.kind,
                .flags = entry.flags,
                .timestamp_ns = entry.timestamp_ns,
            };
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
    /// forever). Publishers wake blocked subscribers through a shared-memory
    /// futex word, so no extra fd or polling interval is required. Returns null
    /// on timeout.
    pub fn takeBlocking(self: *Subscriber, timeout_ns: ?u64) Error!?Received {
        const start = platform.epochNanos();
        while (true) {
            const observed = self.topic.wakeSequence();
            if (try self.take()) |received| return received;

            var remaining: ?u64 = null;
            if (timeout_ns) |timeout| {
                const elapsed = platform.epochNanos() -% start;
                if (elapsed >= timeout) return null;
                remaining = timeout - elapsed;
            }
            self.topic.waitForWake(observed, remaining);
        }
    }
};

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
        .offset = topic.segment.header.data_offset,
        .length = 8,
    };
    try topic.ring.tryPush(.{ .handle = forged, .kind = .data, .flags = 0, .timestamp_ns = 0 });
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
