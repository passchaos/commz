//! Bounded receive-side fragment feedback deadlines, owned by each assembly.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const transport = @import("../../transport/socket.zig");

pub const delay_ns: i64 = 20 * std.time.ns_per_ms;
pub const State = struct {
    available: u32 = 0,
    received: u32 = 0,
    reader_id: types.EntityId = .unknown,
    source: transport.Address = .{},
    attempts: u8 = 0,
    due_ns: i64 = 0,

    /// Newly observed data may expose a gap before any HEARTBEAT arrives.
    /// Wait briefly so ordinary reordering can finish without feedback.
    pub fn observe(self: *State, available: u32, received: u32, reader: types.EntityId, now: i64) void {
        if (available > self.available or received != self.received) self.attempts = 0;
        self.available = @max(self.available, available);
        self.received = received;
        if (!reader.eql(.unknown)) self.reader_id = reader;
        if (self.due_ns == 0 and self.attempts < 4) self.due_ns = now + delay_ns;
    }

    /// One initial request and three timed repeats per unchanged fragment
    /// state. Actual receive progress or a larger advertisement renews it.
    pub fn sent(self: *State, available: u32, received: u32, reader: types.EntityId, now: i64) void {
        self.observe(available, received, reader, now);
        if (self.attempts < 4) self.attempts += 1;
        self.due_ns = if (self.attempts < 4)
            now + (delay_ns << @as(u3, @intCast(self.attempts - 1)))
        else
            0;
    }
};

test "fragment feedback retries stop after three repeats and renew on receive progress" {
    var state: State = .{};
    state.observe(4, 1, .unknown, 0);
    try std.testing.expectEqual(@as(u8, 0), state.attempts);
    try std.testing.expectEqual(delay_ns, state.due_ns);
    for (0..4) |i| {
        const now = state.due_ns;
        state.sent(4, 1, .unknown, now);
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), state.attempts);
        if (i < 3) try std.testing.expect(state.due_ns > now);
    }
    try std.testing.expectEqual(@as(i64, 0), state.due_ns);
    state.observe(4, 1, .unknown, 100);
    try std.testing.expectEqual(@as(i64, 0), state.due_ns);
    state.observe(4, 2, .unknown, 100);
    try std.testing.expectEqual(@as(u8, 0), state.attempts);
    try std.testing.expectEqual(100 + delay_ns, state.due_ns);
}

test "fragment feedback retries retain the directed reader and renew on a larger advertisement" {
    var state: State = .{};
    const reader = types.EntityId.userReader(2, false);
    state.sent(2, 1, reader, 0);
    state.observe(3, 1, .unknown, 1);
    try std.testing.expectEqual(reader, state.reader_id);
    try std.testing.expectEqual(@as(u32, 3), state.available);
    try std.testing.expectEqual(@as(u8, 0), state.attempts);
}
