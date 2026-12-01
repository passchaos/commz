//! Normalize the positive ACK interval before converting microseconds.
const std = @import("std");

pub fn nanoseconds(microseconds: u64) i64 {
    return @as(i64, @intCast(@min(@max(microseconds, 1), 1_000_000))) * std.time.ns_per_us;
}

test "ACK interval conversion supports millisecond and maximum configurations" {
    try std.testing.expectEqual(@as(i64, 1_000_000), nanoseconds(1000));
    try std.testing.expectEqual(@as(i64, 2_000_000), nanoseconds(2000));
    try std.testing.expectEqual(@as(i64, 10_000_000), nanoseconds(10_000));
    try std.testing.expectEqual(@as(i64, 1_000_000_000), nanoseconds(1_000_000));
}

test "ACK interval conversion preserves zero and oversized clamping" {
    try std.testing.expectEqual(@as(i64, 1000), nanoseconds(0));
    try std.testing.expectEqual(@as(i64, 1000), nanoseconds(1));
    try std.testing.expectEqual(@as(i64, 1_000_000_000), nanoseconds(std.math.maxInt(u64)));
}
