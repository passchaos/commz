//! Quantiles for sorted benchmark latency samples, expressed in per mille.
const std = @import("std");

pub fn percentile(sorted: []const u64, per_mille: u10) u64 {
    std.debug.assert(per_mille <= 1000);
    if (sorted.len == 0) return 0;
    const rank: usize = @intCast((@as(u128, sorted.len) * per_mille) / 1000);
    return sorted[@min(rank, sorted.len - 1)];
}

test "p50 p99 and p999 select distinct ranks below the maximum" {
    var values: [10000]u64 = undefined;
    for (&values, 0..) |*value, index| value.* = index;
    try std.testing.expectEqual(@as(u64, 5000), percentile(&values, 500));
    try std.testing.expectEqual(@as(u64, 9900), percentile(&values, 990));
    try std.testing.expectEqual(@as(u64, 9990), percentile(&values, 999));
    try std.testing.expectEqual(@as(u64, 9999), percentile(&values, 1000));
    try std.testing.expectEqual(@as(u64, 0), percentile(&.{}, 999));
    try std.testing.expectEqual(@as(u64, 7), percentile(&.{7}, 999));
}
