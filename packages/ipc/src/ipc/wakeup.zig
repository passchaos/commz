//! Eventfd-based local wakeup adapter for IPC event loops.
//!
//! The shared-memory futex word remains the cross-process wakeup mechanism.
//! This adapter adds a pollable eventfd for same-process event loops and is the
//! building block for future `SCM_RIGHTS`-based cross-process eventfd sharing.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const Error = error{
    UnsupportedPlatform,
    CreateFailed,
    SignalFailed,
    DrainFailed,
    PollFailed,
    InvalidWakeFds,
};

pub const EventFd = struct {
    fd: posix.fd_t,
    /// Write end for pipe-backed platforms. On Linux this equals `fd`
    /// (eventfd is read/write on one descriptor).
    write_fd: posix.fd_t = -1,

    pub fn init() Error!EventFd {
        if (builtin.os.tag == .linux) {
            const flags: c_uint = @intCast(std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
            const fd = std.c.eventfd(0, flags);
            if (fd < 0) return error.CreateFailed;
            return .{ .fd = fd, .write_fd = fd };
        }
        if (builtin.os.tag == .macos) {
            // macOS has no eventfd. A pipe is pollable and works with the same
            // wait/drain API; the publisher writes one byte per signal. Keep
            // both ends non-blocking and close-on-exec so a publisher cannot
            // stall on a full pipe and the descriptors do not leak into exec.
            var fds: [2]posix.fd_t = undefined;
            if (std.c.pipe(&fds) != 0) return error.CreateFailed;
            const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
            for (fds) |fd| {
                _ = std.c.fcntl(fd, @as(c_int, std.c.F.SETFD), @as(c_int, std.c.FD_CLOEXEC));
                const status = std.c.fcntl(fd, @as(c_int, std.c.F.GETFL), @as(c_int, 0));
                if (status >= 0) {
                    _ = std.c.fcntl(fd, @as(c_int, std.c.F.SETFL), status | nonblock);
                }
            }
            return .{ .fd = fds[0], .write_fd = fds[1] };
        }
        return error.UnsupportedPlatform;
    }

    pub fn deinit(self: *EventFd) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        if (self.write_fd >= 0 and self.write_fd != self.fd) {
            _ = std.c.close(self.write_fd);
            self.write_fd = -1;
        }
    }

    /// Increment the eventfd counter. A saturated counter is already readable,
    /// so `WouldBlock` is treated as success.
    pub fn signal(self: *EventFd) Error!void {
        if (builtin.os.tag == .linux) {
            var one: u64 = 1;
            const rc = std.os.linux.write(self.fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
            switch (std.os.linux.errno(rc)) {
                .SUCCESS, .AGAIN => return,
                else => return error.SignalFailed,
            }
        }
        const byte = [_]u8{1};
        const written = std.c.write(self.write_fd, &byte, byte.len);
        if (written == byte.len) return;
        // A non-blocking pipe reports `EAGAIN` when its buffer is full. The
        // reader already has a pending wakeup, so this is success.
        if (written < 0 and std.posix.errno(written) == .AGAIN) return;
        return error.SignalFailed;
    }

    /// Consume the pending counter. A non-readable eventfd is a no-op.
    pub fn drain(self: *EventFd) Error!void {
        if (builtin.os.tag != .linux) {
            // Avoid a blocking read on the pipe when the signal was already
            // consumed by another waiter.
            var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&fds, 0) catch return error.DrainFailed;
            if (ready == 0) return;
        }
        var buffer: [8]u8 = undefined;
        _ = posix.read(self.fd, &buffer) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return error.DrainFailed,
        };
    }

    /// Wait until the eventfd is readable. Returns false on timeout.
    pub fn waitReadable(self: *EventFd, timeout_ns: ?u64) Error!bool {
        var fds = [_]posix.pollfd{.{
            .fd = self.fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const timeout_ms: i32 = if (timeout_ns) |nanoseconds| blk: {
            const milliseconds = (nanoseconds + 999_999) / 1_000_000;
            break :blk @intCast(@min(milliseconds, std.math.maxInt(i32)));
        } else -1;

        const ready = posix.poll(&fds, timeout_ms) catch return error.PollFailed;
        if (ready == 0) return false;
        return (fds[0].revents & posix.POLL.IN) != 0 or
            (fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP)) != 0;
    }
};

test "wakeup: eventfd signal, poll and drain" {
    var event = try EventFd.init();
    defer event.deinit();

    try std.testing.expect(!try event.waitReadable(1_000_000));
    try event.signal();
    try std.testing.expect(try event.waitReadable(0));
    try event.drain();
    try std.testing.expect(!try event.waitReadable(1_000_000));
}

test "wakeup: repeated signals collapse into one readable event" {
    var event = try EventFd.init();
    defer event.deinit();

    try event.signal();
    try event.signal();
    try event.signal();
    try std.testing.expect(try event.waitReadable(0));
    try event.drain();
    try std.testing.expect(!try event.waitReadable(1_000_000));
}
