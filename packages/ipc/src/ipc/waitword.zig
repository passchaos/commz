//! Cross-process 32-bit wait/wake word.
//!
//! Linux uses the futex syscall. Darwin has no futex; `__ulock_wait`/
//! `__ulock_wake` provide the same compare-and-wait primitive on a shared
//! 32-bit word. Other platforms fall back to a bounded sleep-poll so a long
//! timeout cannot delay a publish by the whole interval.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");

const ulock_compare_and_wait_shared: u32 = 3;
extern "c" fn __ulock_wait(operation: u32, addr: ?*anyopaque, value: u64, timeout_us: u32) c_int;
extern "c" fn __ulock_wake(operation: u32, addr: ?*anyopaque, wake_value: u64) c_int;

/// Block while `word.* == expected`, or until `timeout_ns` expires.
/// A null timeout waits indefinitely on Linux/macOS.
pub fn wait32(word: *const u32, expected: u32, timeout_ns: ?u64) void {
    if (timeout_ns) |nanoseconds| {
        if (nanoseconds == 0) return;
    }
    if (builtin.os.tag == .macos) {
        const timeout_us: u32 = if (timeout_ns) |nanoseconds| blk: {
            const microseconds = nanoseconds / 1000 + @intFromBool(nanoseconds % 1000 != 0);
            break :blk @intCast(@min(microseconds, std.math.maxInt(u32)));
        } else 0;
        _ = __ulock_wait(
            ulock_compare_and_wait_shared,
            @ptrCast(@constCast(word)),
            expected,
            timeout_us,
        );
        return;
    }
    if (builtin.os.tag != .linux) {
        platform.sleepNanos(@min(timeout_ns orelse 100_000, 1_000_000));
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

/// Wake up to `count` waiters on `word`.
pub fn wake32(word: *const u32, count: u32) void {
    if (builtin.os.tag == .macos) {
        _ = __ulock_wake(
            ulock_compare_and_wait_shared,
            @ptrCast(@constCast(word)),
            count,
        );
        return;
    }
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
