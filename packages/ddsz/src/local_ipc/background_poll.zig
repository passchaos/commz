//! Background SHM ingress observes the application lease for each drain.
const std = @import("std");
const types = @import("../rtps/types.zig");

pub fn poll(participant: anytype, bus: anytype, now: ?i64) bool {
    if (participant.config.app_thread_data_poll and participant.reactorRunning()) {
        if (participant.application_poll.localLease(now orelse types.monotonicNanos())) |lease|
            return bus.pollExcept(lease.reader);
    }
    return bus.poll();
}

pub fn wakeDelay(participant: anytype, now: ?i64) i64 {
    const window = 100 * std.time.ns_per_ms;
    if (participant.config.app_thread_data_poll and participant.reactorRunning()) {
        if (participant.application_poll.localLease(now orelse types.monotonicNanos())) |lease|
            return @min(window, lease.remaining_ns);
    }
    return window;
}
