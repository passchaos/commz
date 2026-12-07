//! Small platform adapters used by the core. Keeping libc/syscall details here
//! avoids spreading platform-specific code through the shared-memory ABI.

const std = @import("std");
const builtin = @import("builtin");

pub fn pid() u32 {
    return @intCast(std.c.getpid());
}

/// Cached by a mapped segment. The start-time cookie distinguishes a reused
/// PID without adding syscalls to ordinary data-plane operations.
pub fn processIdentity() u64 {
    const process_id = pid();
    return (@as(u64, processBirth(process_id)) << 32) | process_id;
}

fn processBirth(process_id: u32) u32 {
    if (builtin.os.tag != .linux) return 0;
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buffer, "/proc/{d}/stat", .{process_id}) catch return 0;
    const flags: std.c.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
    const fd = std.c.open(path.ptr, flags, @as(c_uint, 0));
    if (fd < 0) return 0;
    defer _ = std.c.close(fd);
    var bytes: [1024]u8 = undefined;
    const length = std.c.read(fd, &bytes, bytes.len);
    if (length <= 0) return 0;
    const text = bytes[0..@intCast(length)];
    const end_name = std.mem.lastIndexOfScalar(u8, text, ')') orelse return 0;
    var fields = std.mem.tokenizeScalar(u8, text[end_name + 1 ..], ' ');
    var field: u32 = 3;
    while (fields.next()) |value| : (field += 1) {
        if (field == 22) return @truncate(std.fmt.parseInt(u64, value, 10) catch return 0);
    }
    return 0;
}

pub fn identityAlive(identity: u64) bool {
    const process_id: u32 = @truncate(identity);
    if (!processAlive(process_id)) return false;
    const expected: u32 = @truncate(identity >> 32);
    if (expected == 0) return true;
    const actual = processBirth(process_id);
    return actual == 0 or actual == expected;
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

/// Process liveness via pidfd readiness. An exited, unreaped process is dead
/// even while its PID still exists. Older kernels fall back to signal zero.
/// Opening a fresh pidfd identifies the current PID occupant; callers still
/// need generation/identity checks when retaining an owner across PID reuse.
pub fn processAlive(pid_value: u32) bool {
    if (pid_value == 0) return false;
    // `owner_pid` comes from shared memory and may be hostile. A value that
    // does not fit `pid_t` cannot name a live process, and casting it would
    // trap in safe modes.
    if (pid_value > std.math.maxInt(std.c.pid_t)) return false;
    // `kill(pid, 0)` is the portable liveness probe. Linux prefers pidfd_open
    // below to observe exited processes; macOS and the BSDs use the
    // signal-zero fallback so stale-segment and dead-subscriber reclaim work
    // outside Linux. Windows has no `kill`; keep the previous conservative
    // behavior until a handle-based backend exists.
    if (builtin.os.tag == .windows) return true;
    if (builtin.os.tag != .linux) return processAliveFallback(pid_value);

    const rc = std.os.linux.pidfd_open(@intCast(pid_value), 0);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {
            const fd: c_int = @intCast(rc);
            defer _ = std.c.close(fd);
            var event: std.c.pollfd = .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
            const ready = std.c.poll(@ptrCast(&event), 1, 0);
            return ready <= 0 or event.revents & std.c.POLL.IN == 0;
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

test "platform: an exited unreaped child is not alive" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) std.c._exit(0);
    defer _ = std.c.waitpid(child, null, 0);
    const opened = std.os.linux.pidfd_open(@intCast(child), 0);
    if (std.os.linux.errno(opened) != .SUCCESS) return error.SkipZigTest;
    const fd: c_int = @intCast(opened);
    defer _ = std.c.close(fd);
    var event: std.c.pollfd = .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(@ptrCast(&event), 1, 2000));
    try std.testing.expect(!processAlive(@intCast(child)));
}
