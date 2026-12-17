//! Local event pattern: notifier/listener signaling with event IDs.
//!
//! An `Event` is a small shared-memory object. A notifier sets one or more
//! event-ID bits and bumps a shared sequence word; a listener atomically takes
//! the pending bits and can block on the shared wait word. Same-process
//! listeners also get an eventfd/pipe so a `WaitSet` can use `poll`.
//!
//! One event object has one listener. For n:m signaling, create one event per
//! listener (or use a fan-out topic). This keeps the event hot path to one
//! atomic OR, one sequence bump and one wait/wake syscall.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const wakeup = @import("wakeup.zig");
const waitword = @import("waitword.zig");

pub const magic: u64 = 0x434D_5A45_5645_4E54; // "CMZEVENT"
pub const version: u32 = 1;
pub const state_bytes: usize = 4096;
pub const max_event_id: u6 = 63;

pub const Error = error{
    UnsupportedPlatform,
    InvalidName,
    InvalidHeader,
    VersionMismatch,
    CreateFailed,
    TruncateFailed,
    MMapFailed,
    SignalFailed,
    WaitFailed,
    WaitSetFull,
    OutOfMemory,
    InvalidWakeFds,
} || wakeup.Error;

pub const EventId = u6;

pub const EventState = extern struct {
    magic: u64,
    version: u32,
    _pad0: u32 = 0,
    seq: std.atomic.Value(u32),
    pending: std.atomic.Value(u64),
    waiters: std.atomic.Value(u32),
    shared: std.atomic.Value(u32),
    _pad: [24]u8 = [_]u8{0} ** 24,

    pub fn initEmpty() EventState {
        return .{
            .magic = 0,
            .version = 0,
            .seq = std.atomic.Value(u32).init(0),
            .pending = std.atomic.Value(u64).init(0),
            .waiters = std.atomic.Value(u32).init(0),
            .shared = std.atomic.Value(u32).init(0),
        };
    }
};

/// Create a shared descriptor for the event state. Linux uses memfd; macOS
/// uses a named `shm_open` object that is unlinked immediately so the fd is
/// the only reference.
fn createEventFd(name: []const u8) Error!posix.fd_t {
    if (builtin.os.tag == .linux) {
        return posix.memfd_create(name, posix.MFD.CLOEXEC | posix.MFD.ALLOW_SEALING) catch
            return error.CreateFailed;
    }
    if (builtin.os.tag == .macos) {
        var name_buf: [64]u8 = undefined;
        const shm_name = std.fmt.bufPrintZ(&name_buf, "/commz-ev-{d}-{x}", .{
            platform.pid(),
            platform.randomU32(),
        }) catch return error.InvalidName;
        // macOS rejects O_CLOEXEC in shm_open; set it with fcntl afterwards.
        const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true };
        const fd = std.c.shm_open(
            shm_name.ptr,
            @intCast(@as(u32, @bitCast(flags))),
            @as(c_uint, 0o600),
        );
        if (fd < 0) return error.CreateFailed;
        _ = std.c.shm_unlink(shm_name.ptr);
        _ = std.c.fcntl(fd, @as(c_int, std.c.F.SETFD), @as(c_int, std.c.FD_CLOEXEC));
        return fd;
    }
    return error.UnsupportedPlatform;
}

pub const Event = struct {
    allocator: std.mem.Allocator,
    fd: posix.fd_t,
    memory: []align(std.heap.page_size_min) u8,
    state: *EventState,
    wake_event: ?wakeup.EventFd = null,
    /// True when `wake_event` was adopted from a peer (via UDS `SCM_RIGHTS`)
    /// and is shared across processes. Local-only wake fds are not used for
    /// shared events because remote notifiers cannot signal them.
    wake_shared: bool = false,
    owns_fd: bool = true,

    pub fn create(allocator: std.mem.Allocator, name: []const u8) Error!*Event {
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;

        const event = try allocator.create(Event);
        errdefer allocator.destroy(event);
        const fd = try createEventFd(name);
        errdefer _ = std.c.close(fd);
        if (std.c.ftruncate(fd, state_bytes) != 0) return error.TruncateFailed;
        const memory = posix.mmap(
            null,
            state_bytes,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch return error.MMapFailed;
        errdefer posix.munmap(memory);

        event.* = .{
            .allocator = allocator,
            .fd = fd,
            .memory = memory,
            .state = @ptrCast(@alignCast(memory.ptr)),
            .wake_event = wakeup.EventFd.init() catch null,
        };
        event.state.* = EventState.initEmpty();
        event.state.magic = magic;
        event.state.version = version;
        return event;
    }

    pub fn attach(allocator: std.mem.Allocator, fd: posix.fd_t) Error!*Event {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
        const event = try allocator.create(Event);
        errdefer allocator.destroy(event);
        const memory = posix.mmap(
            null,
            state_bytes,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch return error.MMapFailed;
        errdefer posix.munmap(memory);
        const state: *EventState = @ptrCast(@alignCast(memory.ptr));
        if (state.magic != magic) return error.InvalidHeader;
        if (state.version != version) return error.VersionMismatch;
        event.* = .{
            .allocator = allocator,
            .fd = fd,
            .memory = memory,
            .state = state,
            .wake_event = wakeup.EventFd.init() catch null,
        };
        event.markShared();
        return event;
    }

    /// Attach shared event state and adopt the peer's wake descriptor(s)
    /// received over `SCM_RIGHTS` (one eventfd on Linux, a read/write pipe pair
    /// on macOS). The event owns `wake_fds` on success.
    pub fn attachWithWake(allocator: std.mem.Allocator, fd: posix.fd_t, wake_fds: []const posix.fd_t) Error!*Event {
        const event = try attach(allocator, fd);
        errdefer event.deinit();
        try event.adoptWakeFds(wake_fds);
        return event;
    }

    /// Return the wake descriptor(s) a peer needs to signal/poll this event:
    /// one eventfd on Linux, or the read and write ends of the pipe on macOS.
    /// The caller must transfer them over `SCM_RIGHTS` before closing. Marks
    /// the wake descriptor as shared so local wait-sets keep polling it.
    pub fn exportWakeFds(self: *Event, out: *[2]posix.fd_t) ?usize {
        const wake = self.wake_event orelse return null;
        out[0] = wake.fd;
        self.wake_shared = true;
        if (builtin.os.tag == .linux or wake.write_fd == wake.fd or wake.write_fd < 0) return 1;
        out[1] = wake.write_fd;
        return 2;
    }

    /// Adopt wake descriptors received over `SCM_RIGHTS`. Linux expects one
    /// eventfd; macOS expects the read and write ends of a pipe. Ownership
    /// transfers to the event on success.
    pub fn adoptWakeFds(self: *Event, wake_fds: []const posix.fd_t) Error!void {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
        var adopted: wakeup.EventFd = undefined;
        if (builtin.os.tag == .linux) {
            if (wake_fds.len != 1) return error.InvalidWakeFds;
            adopted = .{ .fd = wake_fds[0], .write_fd = wake_fds[0] };
        } else {
            if (wake_fds.len != 2) return error.InvalidWakeFds;
            adopted = .{ .fd = wake_fds[0], .write_fd = wake_fds[1] };
        }
        if (self.wake_event) |*old| old.deinit();
        self.wake_event = adopted;
        self.wake_shared = true;
    }

    pub fn deinit(self: *Event) void {
        if (self.wake_event) |*event| event.deinit();
        posix.munmap(self.memory);
        if (self.owns_fd) _ = std.c.close(self.fd);
        self.allocator.destroy(self);
    }

    pub fn markShared(self: *Event) void {
        self.state.shared.store(1, .release);
    }

    pub fn isShared(self: *const Event) bool {
        return self.state.shared.load(.acquire) != 0;
    }

    pub fn notifier(self: *Event) Notifier {
        return .{ .event = self };
    }

    pub fn listener(self: *Event) Listener {
        return .{ .event = self };
    }

    /// Pollable fd for wait-sets. Same-process events expose their local
    /// eventfd/pipe; shared events expose it only after `adoptWakeFds` adopted
    /// a descriptor passed over UDS, so a remote notifier can wake `poll`.
    pub fn wakeFd(self: *const Event) ?posix.fd_t {
        if (self.isShared() and !self.wake_shared) return null;
        if (self.wake_event) |event| return event.fd;
        return null;
    }
};

pub const Notifier = struct {
    event: *Event,

    /// Set one event-ID bit and wake a blocked listener. Multiple IDs coalesce
    /// into one pending mask.
    pub fn notify(self: *Notifier, id: EventId) Error!void {
        const bit = @as(u64, 1) << @intCast(id);
        _ = self.event.state.pending.fetchOr(bit, .acq_rel);
        _ = self.event.state.seq.fetchAdd(1, .acq_rel);
        if (self.event.wake_event) |*wake| wake.signal() catch {};
        if (self.event.state.waiters.load(.acquire) > 0) {
            waitword.wake32(&self.event.state.seq.raw, 1);
        }
    }

    /// Notify several IDs in one operation.
    pub fn notifyMask(self: *Notifier, mask: u64) Error!void {
        if (mask == 0) return;
        _ = self.event.state.pending.fetchOr(mask, .acq_rel);
        _ = self.event.state.seq.fetchAdd(1, .acq_rel);
        if (self.event.wake_event) |*wake| wake.signal() catch {};
        if (self.event.state.waiters.load(.acquire) > 0) {
            waitword.wake32(&self.event.state.seq.raw, 1);
        }
    }
};

pub const Listener = struct {
    event: *Event,

    /// Take the pending mask without blocking.
    pub fn tryWait(self: *Listener) u64 {
        return self.event.state.pending.swap(0, .acquire);
    }

    /// Block until at least one event ID is pending or the timeout expires.
    /// Returns the pending mask, or zero on timeout.
    pub fn wait(self: *Listener, timeout_ns: ?u64) Error!u64 {
        const state = self.event.state;
        const start = platform.epochNanos();
        _ = state.waiters.fetchAdd(1, .acq_rel);
        defer _ = state.waiters.fetchSub(1, .acq_rel);

        while (true) {
            const pending = self.tryWait();
            if (pending != 0) return pending;

            const observed = state.seq.load(.acquire);
            const again = self.tryWait();
            if (again != 0) return again;

            var remaining: ?u64 = null;
            if (timeout_ns) |timeout| {
                const elapsed = platform.epochNanos() -% start;
                if (elapsed >= timeout) return 0;
                remaining = timeout - elapsed;
            }
            waitword.wait32(&state.seq.raw, observed, remaining);
        }
    }
};

pub const max_wait_listeners: usize = 16;

/// Poll-based multiplexer over up to `max_wait_listeners` event objects. When
/// every listener is same-process (has an eventfd/pipe), `wait` uses `poll`; a
/// shared/cross-process listener falls back to a bounded wait on the first
/// listener's sequence word and then rescans. A single shared wake word for the
/// whole set is future work.
pub const WaitSet = struct {
    listeners: [max_wait_listeners]Listener = undefined,
    pending: [max_wait_listeners]u64 = [_]u64{0} ** max_wait_listeners,
    count: usize = 0,

    pub fn add(self: *WaitSet, listener: Listener) Error!void {
        if (self.count >= max_wait_listeners) return error.WaitSetFull;
        self.listeners[self.count] = listener;
        self.count += 1;
    }

    /// Return a bitmask of listener indices that became ready. `pending[i]`
    /// holds the event-ID mask for listener `i`.
    pub fn wait(self: *WaitSet, timeout_ns: ?u64) Error!u64 {
        if (self.count == 0) return 0;
        const start = platform.epochNanos();
        while (true) {
            var ready: u64 = 0;
            for (self.listeners[0..self.count], 0..) |*listener, index| {
                const mask = listener.tryWait();
                if (mask != 0) {
                    self.pending[index] |= mask;
                    ready |= @as(u64, 1) << @intCast(index);
                }
            }
            if (ready != 0) return ready;

            var remaining: ?u64 = null;
            if (timeout_ns) |timeout| {
                const elapsed = platform.epochNanos() -% start;
                if (elapsed >= timeout) return 0;
                remaining = timeout - elapsed;
            }

            if (self.pollLocal(remaining)) |ready_mask| {
                if (ready_mask != 0) return ready_mask;
                // Poll timed out; the loop re-checks the deadline.
                continue;
            }

            // Mixed/shared set: there is no single pollable fd for a remote
            // notifier. Register as a waiter on the first listener and wait
            // on its sequence word for a bounded slice, then rescan all
            // listeners. This avoids the busy-spin of the old fallback.
            const first = &self.listeners[0];
            const observed = first.event.state.seq.load(.acquire);
            const slice_ns = @min(remaining orelse 1_000_000, 1_000_000);
            _ = first.event.state.waiters.fetchAdd(1, .acq_rel);
            waitword.wait32(&first.event.state.seq.raw, observed, slice_ns);
            _ = first.event.state.waiters.fetchSub(1, .acq_rel);
        }
    }

    /// Poll same-process eventfd/pipe fds. Returns null when the set is not
    /// fully local and the caller should use the shared wait-word fallback.
    fn pollLocal(self: *WaitSet, timeout_ns: ?u64) ?u64 {
        var fds: [max_wait_listeners]posix.pollfd = undefined;
        for (self.listeners[0..self.count], 0..) |listener, index| {
            const fd = listener.event.wakeFd() orelse return null;
            fds[index] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
        }
        const timeout_ms: i32 = if (timeout_ns) |nanoseconds| blk: {
            const milliseconds = (nanoseconds + 999_999) / 1_000_000;
            break :blk @intCast(@min(milliseconds, std.math.maxInt(i32)));
        } else -1;
        const ready = posix.poll(fds[0..self.count], timeout_ms) catch return 0;
        if (ready == 0) return 0;

        var mask: u64 = 0;
        for (fds[0..self.count], 0..) |fd, index| {
            if (fd.revents & (posix.POLL.IN | posix.POLL.ERR | posix.POLL.HUP) == 0) continue;
            if (self.listeners[index].event.wake_event) |*wake| wake.drain() catch {};
            const pending = self.listeners[index].tryWait();
            if (pending != 0) {
                self.pending[index] |= pending;
                mask |= @as(u64, 1) << @intCast(index);
            }
        }
        return mask;
    }
};

test "event: notify and wait return the pending event mask" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const event = try Event.create(std.testing.allocator, "event-basic");
    defer event.deinit();
    var notifier = event.notifier();
    var listener = event.listener();

    try std.testing.expectEqual(@as(u64, 0), listener.tryWait());
    try notifier.notify(3);
    const mask = try listener.wait(1_000_000);
    try std.testing.expectEqual(@as(u64, 1 << 3), mask);
    try std.testing.expectEqual(@as(u64, 0), listener.tryWait());
}

test "event: multiple IDs coalesce into one mask" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const event = try Event.create(std.testing.allocator, "event-mask");
    defer event.deinit();
    var notifier = event.notifier();
    var listener = event.listener();

    try notifier.notifyMask((1 << 1) | (1 << 9) | (1 << 63));
    const mask = try listener.wait(1_000_000);
    try std.testing.expectEqual((@as(u64, 1) << 1) | (@as(u64, 1) << 9) | (@as(u64, 1) << 63), mask);
}

test "event: attach round trip" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const event = try Event.create(std.testing.allocator, "event-attach");
    defer event.deinit();
    const fd = std.c.dup(event.fd);
    if (fd < 0) return error.CreateFailed;
    const attached = try Event.attach(std.testing.allocator, fd);
    defer attached.deinit();

    var notifier = attached.notifier();
    var listener = event.listener();
    try notifier.notify(5);
    const mask = try listener.wait(1_000_000);
    try std.testing.expectEqual(@as(u64, 1 << 5), mask);
}

test "event: wait-set multiplexes two same-process events" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const first = try Event.create(std.testing.allocator, "event-set-a");
    defer first.deinit();
    const second = try Event.create(std.testing.allocator, "event-set-b");
    defer second.deinit();

    var set = WaitSet{};
    try set.add(first.listener());
    try set.add(second.listener());

    var notifier = second.notifier();
    try notifier.notify(2);

    const ready = try set.wait(1_000_000);
    try std.testing.expectEqual(@as(u64, 1 << 1), ready);
    try std.testing.expectEqual(@as(u64, 1 << 2), set.pending[1]);
}

test "event: cross-process notify wakes a listener" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const event = try Event.create(std.testing.allocator, "event-proc");
    defer event.deinit();
    event.markShared();

    var listener = event.listener();
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        platform.sleepNanos(50 * std.time.ns_per_ms);
        var notifier = event.notifier();
        _ = notifier.notify(7) catch std.c._exit(1);
        std.c._exit(0);
    }

    const mask = try listener.wait(1_000_000_000);
    try std.testing.expectEqual(@as(u64, 1 << 7), mask);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "event: wait-set handles a shared listener" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const event = try Event.create(std.testing.allocator, "event-set-shared");
    defer event.deinit();
    event.markShared();

    var set = WaitSet{};
    try set.add(event.listener());
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        platform.sleepNanos(50 * std.time.ns_per_ms);
        var notifier = event.notifier();
        _ = notifier.notify(9) catch std.c._exit(1);
        std.c._exit(0);
    }

    const ready = try set.wait(1_000_000_000);
    try std.testing.expectEqual(@as(u64, 1), ready);
    try std.testing.expectEqual(@as(u64, 1 << 9), set.pending[0]);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}
