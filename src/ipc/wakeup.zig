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
};

pub const EventFd = struct {
    fd: posix.fd_t,

    pub fn init() Error!EventFd {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const flags: c_uint = @intCast(std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
        const fd = std.c.eventfd(0, flags);
        if (fd < 0) return error.CreateFailed;
        return .{ .fd = fd };
    }

    pub fn deinit(self: *EventFd) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    /// Increment the eventfd counter. A saturated counter is already readable,
    /// so `WouldBlock` is treated as success.
    pub fn signal(self: *EventFd) Error!void {
        var one: u64 = 1;
        const rc = std.os.linux.write(self.fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
        switch (std.os.linux.errno(rc)) {
            .SUCCESS, .AGAIN => return,
            else => return error.SignalFailed,
        }
    }

    /// Consume the pending counter. A non-readable eventfd is a no-op.
    pub fn drain(self: *EventFd) Error!void {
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
