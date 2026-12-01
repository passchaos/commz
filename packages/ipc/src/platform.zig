//! Small platform adapters used by the core. Keeping libc/syscall details here
//! avoids spreading platform-specific code through the shared-memory ABI.

const std = @import("std");
const builtin = @import("builtin");

pub fn pid() u32 {
    return @intCast(std.c.getpid());
}

/// Monotonic nanoseconds since boot. Used for deadlines, leases and latency
/// sampling; this is not wall-clock time.
pub fn monotonicNanos() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    const sec: u64 = @intCast(ts.sec);
    const nsec: u64 = @intCast(ts.nsec);
    return sec * 1_000_000_000 + nsec;
}

/// Historical alias kept for call sites written before the monotonic switch.
pub const epochNanos = monotonicNanos;

/// Coarse monotonic nanoseconds (tick resolution, typically 1-4 ms). Cheap
/// enough for best-effort deadline rejection on the server hot path; callers
/// that need exact remaining time use `monotonicNanos`.
pub fn coarseMonotonicNanos() u64 {
    var ts: std.c.timespec = undefined;
    const clock_id = if (builtin.os.tag == .linux) std.c.CLOCK.MONOTONIC_COARSE else std.c.CLOCK.MONOTONIC;
    if (std.c.clock_gettime(clock_id, &ts) != 0) return monotonicNanos();
    const sec: u64 = @intCast(ts.sec);
    const nsec: u64 = @intCast(ts.nsec);
    return sec * 1_000_000_000 + nsec;
}

fn fillRandom(bytes: []u8) bool {
    if (builtin.os.tag == .linux) {
        return std.c.getrandom(bytes.ptr, bytes.len, 0) == bytes.len;
    }
    return false;
}

var random_counter: u64 = 0;

fn fallbackRandom() u64 {
    random_counter +%= 1;
    return epochNanos() ^ (@as(u64, pid()) << 32) ^ (random_counter *% 0x9E3779B97F4A7C15);
}

pub fn randomU32() u32 {
    var bytes: [4]u8 = undefined;
    if (fillRandom(&bytes)) {
        return std.mem.bytesToValue(u32, &bytes);
    }
    // Fallback is only used on systems where getrandom is unavailable; mixing
    // the pid and a counter keeps separate processes/calls from sharing ids.
    return @truncate(fallbackRandom());
}

pub fn randomU64() u64 {
    var bytes: [8]u8 = undefined;
    if (fillRandom(&bytes)) {
        return std.mem.bytesToValue(u64, &bytes);
    }
    return fallbackRandom();
}

pub fn sleepNanos(ns: u64) void {
    var ts: std.c.timespec = .{
        .sec = @intCast(ns / 1_000_000_000),
        .nsec = @intCast(ns % 1_000_000_000),
    };
    _ = std.c.nanosleep(&ts, null);
}

pub fn yieldNow() void {
    std.Thread.yield() catch {};
}

/// Process liveness via `pidfd_open`, which does not send a signal and avoids
/// pid-reuse races compared with `kill(pid, 0)`. Older kernels fall back to
/// signal 0 when `pidfd_open` is unavailable.
pub fn processAlive(pid_value: u32) bool {
    if (pid_value == 0) return false;
    // `owner_pid` comes from shared memory and may be hostile. A value that
    // does not fit `pid_t` cannot name a live process, and casting it would
    // trap in safe modes.
    if (pid_value > std.math.maxInt(std.c.pid_t)) return false;
    // `kill(pid, 0)` is the portable liveness probe. Linux prefers pidfd_open
    // below because it avoids pid-reuse races; macOS and the BSDs use the
    // signal-zero fallback so stale-segment and dead-subscriber reclaim work
    // outside Linux. Windows has no `kill`; keep the previous conservative
    // behavior until a handle-based backend exists.
    if (builtin.os.tag == .windows) return true;
    if (builtin.os.tag != .linux) return processAliveFallback(pid_value);

    const rc = std.os.linux.pidfd_open(@intCast(pid_value), 0);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {
            _ = std.c.close(@intCast(rc));
            return true;
        },
        .SRCH => return false,
        .PERM => return true,
        .NOSYS, .INVAL => return processAliveFallback(pid_value),
        else => return false,
    }
}

extern "c" fn kill(pid: std.c.pid_t, sig: c_int) c_int;

fn processAliveFallback(pid_value: u32) bool {
    const rc = kill(@intCast(pid_value), 0);
    if (rc == 0) return true;
    return switch (std.posix.errno(rc)) {
        .PERM => true,
        .SRCH => false,
        else => false,
    };
}

test "platform: timestamps advance and randomness is non-zero" {
    const a = epochNanos();
    const b = epochNanos();
    try std.testing.expect(b >= a);
    try std.testing.expect(randomU32() != 0 or randomU32() != 0);
    try std.testing.expect(randomU64() != 0 or randomU64() != 0);
    try std.testing.expect(processAlive(pid()));
    try std.testing.expect(!processAlive(999_999_999));
}
