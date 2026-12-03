//! Bounded application-thread ingress with exclusive receive-buffer ownership.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const transport = @import("../../transport/socket.zig");

pub const State = struct {
    pub const max_batch = 32;
    const datagram_bytes = 65536;
    const lease_ns = std.time.ns_per_ms;

    storage: []u8 = &.{},
    buffers: [max_batch]transport.Socket.RecvBuffer = undefined,
    claimed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    callbacks_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    control_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    received: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    last_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    next_batch: usize = 1,
    take_ticks: u8 = 0,

    pub fn init(gpa: std.mem.Allocator) !State {
        var self: State = .{};
        self.storage = try gpa.alloc(u8, max_batch * datagram_bytes);
        for (&self.buffers, 0..) |*buffer, i| {
            buffer.* = .{ .data = self.storage[i * datagram_bytes ..][0..datagram_bytes] };
        }
        return self;
    }

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        if (self.storage.len != 0) gpa.free(self.storage);
        self.* = .{};
    }

    pub fn enabled(self: *const State) bool {
        return self.storage.len != 0;
    }

    pub fn inProgress(self: *const State) bool {
        return self.claimed.load(.acquire);
    }

    /// A receiver can arm a deadline after the reactor has calculated its
    /// sleep. Coalesce notification until this receive pass has finished.
    pub fn deadlineChanged(self: *State, previous: i64, due: i64) void {
        if (due == 0 or (previous != 0 and due >= previous)) return;
        if (self.inProgress()) self.control_dirty.store(true, .monotonic);
    }

    /// Keep the reactor off these sockets throughout reception, then allow
    /// a short idle lease before it resumes control and data service.
    pub fn active(self: *const State, now: i64) bool {
        return self.remainingLeaseNs(now) != null;
    }

    /// Bound a reactor wait so it revisits user sockets at lease expiry.
    /// A receive still in progress gets a bounded recheck instead of a
    /// zero-duration wait after its initial lease has elapsed.
    pub fn remainingLeaseNs(self: *const State, now: i64) ?i64 {
        if (!self.enabled()) return null;
        const receiving = self.inProgress();
        const last = self.last_ns.load(.monotonic);
        if (last != 0) {
            const end = last +| lease_ns;
            if (end > now) return end - now;
        }
        return if (receiving) lease_ns else null;
    }

    /// Extend the application lease while a consumer drains queued samples.
    /// An application that takes from a non-empty queue never polls the
    /// socket, so without this the lease would expire and the reactor would
    /// resume reception while the consumer is still working. If the reactor
    /// drains faster than the consumer, the reader then reaches its
    /// resource limit and rejects samples that were acknowledged. The clock
    /// read is amortized over 64 takes, far inside the 1 ms lease.
    pub fn noteTake(self: *State) void {
        if (!self.enabled()) return;
        if (self.take_ticks != 0) {
            self.take_ticks -= 1;
            return;
        }
        self.take_ticks = 63;
        self.last_ns.store(types.monotonicNanos(), .monotonic);
    }

    /// One nonblocking syscall per address family. Saturated batches grow
    /// geometrically to the transport's 32-datagram limit; an idle or short
    /// receive resets the next call to one, keeping sparse replies cheap.
    pub fn receive(self: *State, participant: anytype, comptime dispatch: anytype) bool {
        if (!self.enabled()) return false;
        if (self.claimed.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return false;
        defer self.claimed.store(false, .release);
        defer if (self.control_dirty.swap(false, .acq_rel)) participant.wake();
        // The lease tells a background reactor to yield the user sockets
        // while the application polls them. Without a reactor there is
        // nothing to wake, and the clock read plus eventfd write would be
        // paid on every empty poll of a single-threaded latency loop.
        if (participant.reactorRunning()) {
            const now = types.monotonicNanos();
            const previous = self.last_ns.swap(now, .monotonic);
            if (previous == 0 or now - previous >= lease_ns) participant.wake();
        }
        const limit = self.next_batch;
        var full = false;
        var total: usize = 0;
        for ([_]transport.Socket{ participant.user_uc, participant.user_uc6 }) |socket| {
            if (socket.fd < 0) continue;
            const n = socket.recvMany(self.buffers[0..limit]) catch continue;
            full = full or n == limit;
            total += n;
            for (self.buffers[0..n]) |*buffer| {
                dispatch(participant, buffer.data[0..buffer.len], buffer.src);
                _ = self.received.fetchAdd(1, .monotonic);
            }
        }
        self.next_batch = if (total != 0 and full) @min(limit * 2, max_batch) else 1;
        return total != 0;
    }
};

test "application take activity extends the lease without a clock read per sample" {
    var state = try State.init(std.testing.allocator);
    defer state.deinit(std.testing.allocator);
    const before = types.monotonicNanos();
    state.noteTake();
    const last = state.last_ns.load(.monotonic);
    try std.testing.expect(last >= before);
    // Throttled takes keep the previous stamp and still leave a usable lease.
    state.noteTake();
    try std.testing.expectEqual(last, state.last_ns.load(.monotonic));
    try std.testing.expect(state.remainingLeaseNs(types.monotonicNanos()) != null);
}

test "application polling lease waits expire and long receives keep a bounded recheck" {
    const lease_ns = std.time.ns_per_ms;
    var state = try State.init(std.testing.allocator);
    defer state.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?i64, null), state.remainingLeaseNs(0));
    state.last_ns.store(100, .monotonic);
    try std.testing.expectEqual(@as(?i64, lease_ns), state.remainingLeaseNs(100));
    try std.testing.expectEqual(@as(?i64, 1), state.remainingLeaseNs(100 + lease_ns - 1));
    try std.testing.expectEqual(@as(?i64, null), state.remainingLeaseNs(100 + lease_ns));
    state.claimed.store(true, .monotonic);
    try std.testing.expectEqual(@as(?i64, lease_ns), state.remainingLeaseNs(100 + 2 * lease_ns));
    state.last_ns.store(0, .monotonic);
    try std.testing.expectEqual(@as(?i64, lease_ns), state.remainingLeaseNs(100 + 2 * lease_ns));
}

/// Optional ingress for destructive takes when no cached sample is ready.
/// Receiving happens before the caller acquires the participant mutex, so
/// the local-bus drain keeps the bus -> participant lock order. The local
/// shared-memory subscription is checked first: a busy local topic then
/// never pays for the UDP receive syscalls.
pub fn readyForTake(reader: anytype, local_checked: bool) bool {
    if (reader.queue_nonempty.load(.acquire)) return true;
    if (!reader.participant.config.app_thread_data_poll) return false;
    var has_local = local_checked;
    if (!local_checked) {
        const local = reader.participant.pollLocalReader(reader);
        has_local = local != .no_subscription;
        if (reader.queue_nonempty.load(.acquire)) return true;
    }
    // A reader whose matched writers are all local receives through the local
    // bus; polling the UDP sockets on every empty poll only delays the next
    // local check. Poll UDP every 256th empty poll instead. A UDP fallback
    // from a local writer (degraded topic or full queue) is still observed
    // within a few microseconds, and any remote match restores full-rate
    // polling.
    const local_only = has_local and reader.remote_matched.load(.monotonic) == 0;
    if (!local_only or reader.udp_poll_ticks.load(.monotonic) == 0) {
        _ = reader.participant.pollUserData();
        reader.udp_poll_ticks.store(255, .monotonic);
    } else {
        _ = reader.udp_poll_ticks.fetchSub(1, .monotonic);
    }
    return reader.queue_nonempty.load(.acquire);
}
