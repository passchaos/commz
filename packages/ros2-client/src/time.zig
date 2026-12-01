//! ROS 2 time types (`builtin_interfaces/msg/Time` and `Duration`) and the
//! system clock used by the client.
const std = @import("std");
const ddsz = @import("ddsz");

pub const Time = struct {
    sec: i32 = 0,
    nanosec: u32 = 0,
};

pub const Duration = struct {
    sec: i32 = 0,
    nanosec: u32 = 0,
};

/// Wall-clock time since the Unix epoch (`CLOCK_REALTIME`).
pub fn now() Time {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.REALTIME, &ts);
    return .{ .sec = @intCast(ts.sec), .nanosec = @intCast(ts.nsec) };
}

/// Monotonic nanoseconds for measuring intervals, not for ROS timestamps.
pub fn steadyNanos() i64 {
    return ddsz.rtps.types.monotonicNanos();
}

pub fn timeToNanos(value: Time) i64 {
    return @as(i64, value.sec) * std.time.ns_per_s + @as(i64, value.nanosec);
}

pub fn timeFromNanos(ns: i64) Time {
    const secs = @divFloor(ns, std.time.ns_per_s);
    const rem = @mod(ns, std.time.ns_per_s);
    return .{ .sec = @intCast(secs), .nanosec = @intCast(rem) };
}

pub fn durationToNanos(value: Duration) i64 {
    return @as(i64, value.sec) * std.time.ns_per_s + @as(i64, value.nanosec);
}

pub fn durationFromNanos(ns: i64) Duration {
    const secs = @divFloor(ns, std.time.ns_per_s);
    const rem = @mod(ns, std.time.ns_per_s);
    return .{ .sec = @intCast(secs), .nanosec = @intCast(rem) };
}

test "time conversions round trip" {
    const t = timeFromNanos(1234 * std.time.ns_per_s + 5678);
    try std.testing.expectEqual(@as(i32, 1234), t.sec);
    try std.testing.expectEqual(@as(u32, 5678), t.nanosec);
    try std.testing.expectEqual(@as(i64, 1234 * std.time.ns_per_s + 5678), timeToNanos(t));

    const d = durationFromNanos(-2 * std.time.ns_per_s + 5);
    try std.testing.expectEqual(@as(i32, -2), d.sec);
    try std.testing.expectEqual(@as(u32, 5), d.nanosec);
    try std.testing.expectEqual(@as(i64, -2 * std.time.ns_per_s + 5), durationToNanos(d));
}

test "now is after the epoch" {
    const t = now();
    try std.testing.expect(t.sec > 1_600_000_000);
    try std.testing.expect(t.nanosec < std.time.ns_per_s);
}
