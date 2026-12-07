//! Complete every payload read before transferring a native writer loan.
const std = @import("std");

/// Partition the snapshot in place: RTPS routes first, native routes last.
/// `local(true)` delivers only readers without a usable native subscription.
/// A rejected native publication retains the loan, permitting the second
/// half of the snapshot to fall back without copying the payload to scratch.
pub fn deliver(routes: anytype, context: anytype, comptime Ops: type) !void {
    var native = false;
    defer Ops.close(context, native);
    var rtps_end: usize = 0;
    for (0..routes.len) |index| {
        if (Ops.ready(context, routes[index])) continue;
        std.mem.swap(@TypeOf(routes[index]), &routes[index], &routes[rtps_end]);
        rtps_end += 1;
    }
    Ops.local(context, true);
    for (routes[0..rtps_end]) |route| try Ops.send(context, route);
    native = Ops.publish(context);
    // Native publication can let a consumer release and a producer reuse
    // the block immediately. No callback below may read it on success.
    if (native) return;
    Ops.local(context, false);
    for (routes[rtps_end..]) |route| try Ops.send(context, route);
}

const Probe = struct {
    bytes: [4]u8 = "data".*,
    accept: bool = true,
    fail_send: bool = false,
    published: bool = false,
    closed: bool = false,
    native_closed: bool = false,
    sent: u8 = 0,
    local_calls: u8 = 0,

    fn ready(_: *Probe, route: u8) bool {
        return route >= 2;
    }
    fn local(self: *Probe, _: bool) void {
        std.debug.assert(std.mem.eql(u8, &self.bytes, "data"));
        self.local_calls += 1;
    }
    fn send(self: *Probe, route: u8) !void {
        try std.testing.expectEqualStrings("data", &self.bytes);
        if (self.fail_send) return error.SendFailed;
        const bit: u8 = @as(u8, 1) << @intCast(route);
        try std.testing.expect(self.sent & bit == 0);
        self.sent |= bit;
    }
    fn publish(self: *Probe) bool {
        self.published = true;
        if (!self.accept) return false;
        // Model an immediate take/release/re-loan on any native layout.
        self.bytes = "new!".*;
        return true;
    }
    fn close(self: *Probe, native: bool) void {
        self.closed = true;
        self.native_closed = native;
    }
};

test "writer loan delivery finishes payload reads before native reuse" {
    var probe: Probe = .{};
    var routes = [_]u8{ 2, 0, 3, 1 };
    try deliver(&routes, &probe, Probe);
    try std.testing.expectEqual(@as(u8, 0b0011), probe.sent);
    try std.testing.expectEqual(@as(u8, 1), probe.local_calls);
    try std.testing.expect(probe.published and probe.closed and probe.native_closed);
}

test "writer loan rejection sends each snapshot route once while owned" {
    var probe: Probe = .{ .accept = false };
    var routes = [_]u8{ 2, 0, 3, 1 };
    try deliver(&routes, &probe, Probe);
    try std.testing.expectEqual(@as(u8, 0b1111), probe.sent);
    try std.testing.expectEqual(@as(u8, 2), probe.local_calls);
    try std.testing.expect(probe.published and probe.closed and !probe.native_closed);
}

test "writer loan send failure closes an unpublished native loan" {
    var probe: Probe = .{ .fail_send = true };
    var routes = [_]u8{ 2, 0 };
    try std.testing.expectError(error.SendFailed, deliver(&routes, &probe, Probe));
    try std.testing.expect(!probe.published and probe.closed and !probe.native_closed);
}
