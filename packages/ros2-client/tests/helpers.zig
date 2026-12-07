const std = @import("std");
const ros2 = @import("ros2_client");
const ddsz = ros2.ddsz;

pub fn waitForDiscovery(a: *ros2.Context, b: *ros2.Context, timeout_ms: u64) !void {
    const deadline = ddsz.rtps.types.monotonicNanos() +
        @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        if (a.participant.participants.contains(b.participant.guid_prefix) and
            b.participant.participants.contains(a.participant.guid_prefix)) return;
        try a.step(5);
        try b.step(5);
    }
    return error.DiscoveryTimeout;
}
