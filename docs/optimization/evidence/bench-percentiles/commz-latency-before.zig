const std = @import("std");
fn percentile(sorted: []const u64, p: usize) u64 {
    if (sorted.len == 0) return 0;
    const index = @min((sorted.len * p) / 100, sorted.len - 1);
    return sorted[index];
}
test "p999 must differ from max for a ten-thousand-sample ramp" {
 var values: [10000]u64 = undefined;
 for (&values, 0..) |*v, i| v.* = i;
 try std.testing.expectEqual(@as(u64, 9990), percentile(&values, 999));
}
