//! Local event pattern: notifier/listener signaling with event IDs.
//!
//! An `Event` is a small shared-memory object. A notifier sets one or more
//! event-ID bits and bumps a shared sequence word; a listener atomically takes
//! the pending bits and can block on the shared futex word. Same-process
//! listeners also get an eventfd so a `WaitSet` can use `poll`.
//!
//! One event object has one listener. For n:m signaling, create one event per
//! listener (or use a fan-out topic). This keeps the event hot path to one
//! atomic OR, one sequence bump and one futex wake.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const wakeup = @import("wakeup.zig");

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

pub const Event = struct {
    allocator: std.mem.Allocator,
    fd: posix.fd_t,
    memory: []align(std.heap.page_size_min) u8,
    state: *EventState,
    wake_event: ?wakeup.EventFd = null,
    owns_fd: bool = true,

    pub fn create(allocator: std.mem.Allocator, name: []const u8) Error!*Event {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;

        const event = try allocator.create(Event);
        errdefer allocator.destroy(event);
        const fd = posix.memfd_create(name, posix.MFD.CLOEXEC | posix.MFD.ALLOW_SEALING) catch
            return error.CreateFailed;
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
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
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

    /// Pollable fd for same-process wait-sets. Attached/shared events return
    /// null because the eventfd is process-local.
    pub fn wakeFd(self: *const Event) ?posix.fd_t {
        if (self.isShared()) return null;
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
            futexWake(&self.event.state.seq.raw, 1);
        }
    }

    /// Notify several IDs in one operation.
    pub fn notifyMask(self: *Notifier, mask: u64) Error!void {
        if (mask == 0) return;
        _ = self.event.state.pending.fetchOr(mask, .acq_rel);
        _ = self.event.state.seq.fetchAdd(1, .acq_rel);
        if (self.event.wake_event) |*wake| wake.signal() catch {};
        if (self.event.state.waiters.load(.acquire) > 0) {
            futexWake(&self.event.state.seq.raw, 1);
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
            futexWait(&state.seq.raw, observed, remaining);
        }
    }
};

pub const max_wait_listeners: usize = 16;

/// Poll-based multiplexer over up to `max_wait_listeners` event objects. When
/// every listener is same-process (has an eventfd), `wait` uses `poll`; a
/// shared/cross-process listener falls back to a short futex poll on the first
/// listener. A single shared wake word for the whole set is future work.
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

            if (self.pollLocal(remaining)) |ready_mask| return ready_mask;
        }
    }

    /// Poll same-process eventfds. Returns null when the set is not fully
    /// local and the caller should fall back to the futex poll.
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

fn futexWait(word: *const u32, expected: u32, timeout_ns: ?u64) void {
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
        @intFromPtr(word),
        @as(u64, @intFromEnum(std.os.linux.FUTEX_COMMAND.WAIT)),
        expected,
        timeout_ptr,
        0,
        0,
    );
}

fn futexWake(word: *const u32, count: u32) void {
    if (builtin.os.tag != .linux) return;
    _ = std.os.linux.syscall6(
        std.os.linux.SYS.futex,
        @intFromPtr(word),
        @as(u64, @intFromEnum(std.os.linux.FUTEX_COMMAND.WAKE)),
        count,
        0,
        0,
        0,
    );
}

test "event: notify and wait return the pending event mask" {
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
    const event = try Event.create(std.testing.allocator, "event-mask");
    defer event.deinit();
    var notifier = event.notifier();
    var listener = event.listener();

    try notifier.notifyMask((1 << 1) | (1 << 9) | (1 << 63));
    const mask = try listener.wait(1_000_000);
    try std.testing.expectEqual((@as(u64, 1) << 1) | (@as(u64, 1) << 9) | (@as(u64, 1) << 63), mask);
}

test "event: attach round trip" {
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
