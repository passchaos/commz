//! Cooperative event-thread polling while applications receive user traffic.
const std = @import("std");

pub fn spinNanoseconds(microseconds: u64, comptime maximum: u64) i64 {
    const limited = @min(microseconds, maximum);
    return @as(i64, @intCast(limited)) * std.time.ns_per_us;
}

pub fn run(participant: anytype, comptime Ops: type) void {
    const spin_ns = spinNanoseconds(participant.config.spin_us, 1_000_000_000);
    var idle_since = Ops.now(participant);
    var handled = false;
    while (participant.running.load(.acquire)) {
        // The application already polls user traffic. A full step services
        // timers and discovery, then blocks with the application lease bound.
        if (spin_ns == 0 or (participant.config.app_thread_data_poll and Ops.applicationActive(participant, Ops.now(participant)))) {
            Ops.step(participant, 50) catch {};
            idle_since = Ops.now(participant);
            handled = false;
            continue;
        }
        if (Ops.drain(participant)) {
            idle_since = Ops.now(participant);
            handled = true;
            continue;
        }
        // An application that owns reception may be busy draining its queue
        // instead of polling the socket, so its lease can expire mid-burst.
        // Never spin in that mode: the spin steals the pinned core from the
        // drain loop. The control step below still drains user sockets once
        // when the application stops, so takeover is preserved.
        if (participant.config.app_thread_data_poll) {
            Ops.step(participant, 50) catch {};
            idle_since = Ops.now(participant);
            handled = false;
            continue;
        }
        // Blocking right after handing samples over yields the core to a
        // polling consumer; spinning here delays it by the whole idle budget.
        if (!handled and Ops.now(participant) - idle_since < spin_ns) {
            Ops.spin(participant);
            continue;
        }
        const before = Ops.activity(participant);
        Ops.step(participant, 50) catch {};
        handled = Ops.activity(participant) != before;
        idle_since = Ops.now(participant);
    }
}

const Probe = struct {
    config: struct { spin_us: u64, app_thread_data_poll: bool } = .{ .spin_us = 200, .app_thread_data_poll = true },
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    stop_after_steps: u32 = 1,
    application_active: bool = false,
    acquire_on_drain: bool = false,
    pending_drains: u32 = 0,
    step_delivers: bool = false,
    drains: u32 = 0,
    spins: u32 = 0,
    spins_since_step: u32 = 0,
    last_step_spins: u32 = 0,
    activity_count: u64 = 0,
    control_steps: u32 = 0,
    active_checks: u32 = 0,
    clock: i64 = 0,

    fn now(self: *Probe) i64 {
        self.clock += 50 * std.time.ns_per_us;
        return self.clock;
    }
    fn applicationActive(self: *Probe, _: i64) bool {
        self.active_checks += 1;
        return self.application_active;
    }
    fn drain(self: *Probe) bool {
        self.drains += 1;
        if (self.acquire_on_drain) self.application_active = true;
        if (self.pending_drains == 0) return false;
        self.pending_drains -= 1;
        return true;
    }
    fn spin(self: *Probe) void {
        self.spins += 1;
        self.spins_since_step += 1;
    }
    fn activity(self: *Probe) u64 {
        return self.activity_count;
    }
    fn step(self: *Probe, timeout: i32) !void {
        try std.testing.expectEqual(@as(i32, 50), timeout);
        self.control_steps += 1;
        self.last_step_spins = self.spins_since_step;
        self.spins_since_step = 0;
        if (self.step_delivers) self.activity_count += 1;
        if (self.control_steps >= self.stop_after_steps) self.running.store(false, .release);
    }
};

test "reactor scheduling services control instead of spinning on application-owned traffic" {
    var owner: Probe = .{ .application_active = true };
    run(&owner, Probe);
    try std.testing.expectEqual(@as(u32, 0), owner.drains);
    try std.testing.expectEqual(@as(u32, 1), owner.control_steps);
}

test "reactor scheduling never spins while an application owns reception" {
    // The application may be draining queued samples instead of polling the
    // socket, so its lease can expire mid-burst. The reactor must service
    // control without burning the pinned core in a spin.
    var owner: Probe = .{};
    run(&owner, Probe);
    try std.testing.expectEqual(@as(u32, 1), owner.control_steps);
    try std.testing.expectEqual(@as(u32, 0), owner.spins);
}

test "reactor scheduling blocks instead of spinning after handing off samples" {
    var busy: Probe = .{ .pending_drains = 1 };
    busy.config.app_thread_data_poll = false;
    run(&busy, Probe);
    try std.testing.expectEqual(@as(u32, 2), busy.drains);
    try std.testing.expectEqual(@as(u32, 0), busy.spins);
    try std.testing.expectEqual(@as(u32, 1), busy.control_steps);
}

test "reactor scheduling does not spin after a blocking step handed off data" {
    var delivering: Probe = .{ .step_delivers = true, .stop_after_steps = 2 };
    delivering.config.app_thread_data_poll = false;
    run(&delivering, Probe);
    try std.testing.expectEqual(@as(u32, 2), delivering.control_steps);
    // The first step follows the ordinary idle spin; the handoff it performs
    // must send the loop straight back to blocking instead of spinning.
    try std.testing.expect(delivering.spins > 0);
    try std.testing.expectEqual(@as(u32, 0), delivering.last_step_spins);
}

test "reactor scheduling observes application takeover during an idle spin" {
    var owner: Probe = .{ .acquire_on_drain = true };
    run(&owner, Probe);
    try std.testing.expectEqual(@as(u32, 1), owner.drains);
    try std.testing.expectEqual(@as(u32, 1), owner.control_steps);
    var background: Probe = .{};
    background.config.app_thread_data_poll = false;
    run(&background, Probe);
    try std.testing.expect(background.drains > 0);
    try std.testing.expectEqual(@as(u32, 1), background.control_steps);
    try std.testing.expectEqual(@as(u32, 0), background.active_checks);
}

test "receive spin interval widens before multiplication and preserves separate caps" {
    try std.testing.expectEqual(@as(i64, 0), spinNanoseconds(0, 1_000_000));
    try std.testing.expectEqual(@as(i64, 200_000), spinNanoseconds(200, 1_000_000));
    try std.testing.expectEqual(@as(i64, 5_000_000), spinNanoseconds(5000, 1_000_000));
    try std.testing.expectEqual(@as(i64, 1_000_000_000), spinNanoseconds(std.math.maxInt(u64), 1_000_000));
    try std.testing.expectEqual(@as(i64, 2_000_000_000), spinNanoseconds(2_000_000, 1_000_000_000));
    try std.testing.expectEqual(@as(i64, 1_000_000_000_000), spinNanoseconds(std.math.maxInt(u64), 1_000_000_000));
}
