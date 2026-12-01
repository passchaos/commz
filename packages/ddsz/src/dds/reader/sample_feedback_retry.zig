//! Retry whole-sample requests independently of writer heartbeat cadence.
const std = @import("std");
pub const delay_ns: i64 = 20 * std.time.ns_per_ms;

pub const State = struct {
    base: i64 = 0,
    retries: u8 = 0,
    due_ns: i64 = 0,

    pub fn request(self: *State, base: i64, now: i64) void {
        if (self.base != base) {
            self.* = .{ .base = base, .due_ns = now + delay_ns };
        } else if (self.due_ns == 0 and self.retries < 3) {
            self.due_ns = now + delay_ns;
        }
    }

    /// Event-driven requests do not consume the three automatic repeats.
    /// A changing cumulative receive base gives the next gap a fresh budget.
    pub fn poll(self: *State, now: i64) bool {
        if (self.due_ns == 0 or self.due_ns > now) return false;
        self.retries += 1;
        self.due_ns = if (self.retries < 3)
            now + (delay_ns << @as(u3, @intCast(self.retries)))
        else
            0;
        return true;
    }

    pub fn clear(self: *State) void {
        self.* = .{};
    }
};

test "sample feedback retries are bounded and renew when the cumulative gap advances" {
    var state: State = .{};
    state.request(1, 0);
    for (0..3) |i| {
        const due = state.due_ns;
        try std.testing.expect(state.poll(due));
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), state.retries);
        state.request(1, due);
    }
    try std.testing.expectEqual(@as(i64, 0), state.due_ns);
    state.request(2, 200);
    try std.testing.expectEqual(@as(u8, 0), state.retries);
    try std.testing.expectEqual(200 + delay_ns, state.due_ns);
}

test "sample feedback early polling and completion cannot create extra requests" {
    var state: State = .{};
    state.request(1, 1);
    try std.testing.expect(!state.poll(1));
    state.clear();
    try std.testing.expect(!state.poll(1 + 100 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u8, 0), state.retries);
}
