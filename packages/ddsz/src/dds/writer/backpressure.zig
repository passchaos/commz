//! Reliable writer history backpressure and ACK progress.
const std = @import("std");
const posix = std.posix;
const types = @import("../../rtps/types.zig");
const Error = @import("../participant.zig").Error;

pub fn canAccept(writer: anytype, incoming: usize, incoming_bytes: usize, comptime ops: anytype) bool {
    const window = writer.inflight_window_bytes;
    // A batch larger than the window cannot be paced; let it through and
    // rely on fragmentation/reassembly rather than blocking forever.
    if (window != 0 and incoming_bytes <= window and
        writer.inflight_bytes +| incoming_bytes > window)
    {
        // Only pace when a reliable reader can acknowledge the bytes. A
        // writer with no reliable reader has no socket to overrun and
        // should keep the resource-limit behavior.
        for (writer.matched.items) |reader| {
            if (reader.reliable) return false;
        }
    }
    const depth = ops.historyDepth(writer);
    const live = writer.history.items.len - writer.history_head;
    if (live + incoming <= depth) return true;
    const drop = live + incoming - depth;
    const drop_last_index = writer.history_head + drop - 1;
    if (drop_last_index >= writer.history.items.len) return true;
    const drop_last_sn = writer.history.items[drop_last_index].sn.toI64();
    for (writer.matched.items) |reader| {
        if (!reader.reliable) continue;
        // A reader that disabled positive ACKs never acknowledges; waiting
        // for it would block the writer forever.
        if (reader.disable_positive_acks) continue;
        if (reader.acked_through < drop_last_sn) return false;
    }
    return true;
}

/// Wait until the writer history has room for `incoming` samples and
/// `incoming_bytes` of payload without discarding unacknowledged data or
/// overrunning the peer's pacing window. Reliable writers apply
/// backpressure for at most `max_blocking_time`; the event thread must
/// never call this (it would block the thread that processes ACKNACKs).
pub fn wait(participant: anytype, writer: anytype, incoming: usize, incoming_bytes: usize, comptime ops: anytype) Error!void {
    if (!writer.qos.isReliable()) return;
    // The deadline and heartbeat schedule only matter once the writer
    // actually has to block. Computing them before the first history
    // check cost two clock reads on every reliable write.
    const block_ns = writer.qos.reliability.max_blocking_time.toNanos();
    var deadline: i64 = 0;
    var next_hb_ns: i64 = 0;
    var published = false;
    defer if (published) writer.wait_incoming.store(0, .release);
    while (true) {
        participant.mutex.lock();
        const can_append = canAccept(writer, incoming, incoming_bytes, ops);
        participant.mutex.unlock();
        if (can_append) return;
        const now = types.monotonicNanos();
        if (!published) {
            published = true;
            deadline = now +| block_ns;
            next_hb_ns = now + 10 * std.time.ns_per_ms;
            writer.wait_incoming.store(@intCast(@min(incoming, std.math.maxInt(u32))), .release);
        }
        if (now >= deadline) return error.Timeout;
        if (now >= next_hb_ns) {
            // A blocked writer sends no data, so the reader has nothing to
            // acknowledge; prompt it with a heartbeat.
            ops.heartbeat(participant, writer, false);
            next_hb_ns = now + 10 * std.time.ns_per_ms;
        }
        const application_drives = !participant.reactorRunning();
        if (application_drives) {
            // A step-driven caller is also the ACK receiver. Waiting
            // only on space_fd would strand ACKs on the UDP socket.
            // These drains queue reader notifications; they do not run
            // the normal reader-listener dispatch from step().
            if (participant.local_bus) |bus| _ = bus.poll();
            if (participant.user_uc.fd >= 0) _ = ops.drain(participant, participant.user_uc);
            if (participant.user_uc6.fd >= 0) _ = ops.drain(participant, participant.user_uc6);
            ops.acks(participant, types.monotonicNanos());
        }
        if (writer.space_fd < 0) {
            _ = std.os.linux.nanosleep(&std.os.linux.timespec{ .sec = 0, .nsec = 50 * std.time.ns_per_us }, null);
            continue;
        }
        // Drain a stale signal, re-check to close the race, then block
        // until an ACKNACK frees history space.
        var counter: u64 = 0;
        _ = std.posix.read(writer.space_fd, std.mem.asBytes(&counter)) catch {};
        participant.mutex.lock();
        const can_now = canAccept(writer, incoming, incoming_bytes, ops);
        participant.mutex.unlock();
        if (can_now) return;
        const poll_now = types.monotonicNanos();
        if (poll_now >= deadline) return error.Timeout;
        const remaining_ns = @min(deadline, next_hb_ns) - poll_now;
        if (remaining_ns <= 0) continue;
        var fds: [3]posix.pollfd = undefined;
        fds[0] = .{ .fd = writer.space_fd, .events = posix.POLL.IN, .revents = 0 };
        var fd_count: usize = 1;
        if (application_drives) {
            for ([_]posix.fd_t{ participant.user_uc.fd, participant.user_uc6.fd }) |fd| {
                if (fd < 0) continue;
                fds[fd_count] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
                fd_count += 1;
            }
        }
        const remaining_ms: i32 = @intCast(@max(1, @divTrunc(remaining_ns, std.time.ns_per_ms)));
        _ = posix.poll(fds[0..fd_count], remaining_ms) catch return error.Timeout;
    }
}

pub fn signal(writer: anytype) void {
    if (writer.space_fd < 0) return;
    const one: u64 = 1;
    _ = std.os.linux.write(writer.space_fd, std.mem.asBytes(&one), @sizeOf(u64));
}
