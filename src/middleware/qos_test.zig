const std = @import("std");
const writer = @import("qos.zig").writer;
const reader = @import("qos.zig").reader;

test "middleware: QoS duration conversion bounds unsigned nanoseconds" {
    const boundary = @as(u64, std.math.maxInt(i32)) * std.time.ns_per_s;
    const finite = writer(.{ .deadline_ns = boundary - 1, .lifespan_ns = 1500000000 });
    try std.testing.expect(!finite.deadline.isInfinite());
    try std.testing.expectEqual(std.math.maxInt(i32) - 1, finite.deadline.seconds);
    try std.testing.expectEqual(@as(i32, 1), finite.lifespan.seconds);
    try std.testing.expectEqual(@as(u32, 1 << 31), finite.lifespan.fraction);
    const huge = writer(.{ .deadline_ns = std.math.maxInt(u64), .lifespan_ns = boundary, .liveliness_lease_ns = std.math.maxInt(u64) });
    try std.testing.expect(huge.deadline.isInfinite());
    try std.testing.expect(huge.lifespan.isInfinite());
    try std.testing.expect(huge.liveliness.lease_duration.isInfinite());
    try std.testing.expect(reader(.{ .deadline_ns = std.math.maxInt(u64) }).deadline.isInfinite());
}

const middleware = @import("../middleware.zig");

test "middleware: invalid topic QoS is rejected before creating backend endpoints" {
    inline for (.{ middleware.BackendKind.local, middleware.BackendKind.dds, middleware.BackendKind.ros2 }) |backend| {
        var mw = try middleware.Middleware.init(std.testing.allocator, .{
            .backend = backend,
            .domain_id = if (backend == .dds) 185 else 186,
            .start_reactor = false,
            .dds_local_ipc = false,
        });
        defer mw.deinit();
        const counts = switch (mw.backend) {
            .local => [2]usize{ 0, 0 },
            .dds => |value| [2]usize{ value.participant.writers.items.len, value.participant.readers.items.len },
            .ros2 => |value| [2]usize{ value.context.participant.writers.items.len, value.context.participant.readers.items.len },
        };
        try std.testing.expectError(error.InvalidDepth, mw.createRawTopic(.{ .name = "/mw/bad-qos", .qos = .{ .depth = 0 } }));
        try std.testing.expectError(error.InvalidDeadline, mw.createRawTopic(.{ .name = "/mw/bad-qos", .qos = .{ .deadline_ns = 0 } }));
        try std.testing.expectError(error.InvalidLifespan, mw.createRawTopic(.{ .name = "/mw/bad-qos", .qos = .{ .lifespan_ns = 0 } }));
        try std.testing.expectError(error.InvalidLivelinessLease, mw.createRawTopic(.{ .name = "/mw/bad-qos", .qos = .{ .liveliness_lease_ns = 0 } }));
        const after = switch (mw.backend) {
            .local => [2]usize{ 0, 0 },
            .dds => |value| [2]usize{ value.participant.writers.items.len, value.participant.readers.items.len },
            .ros2 => |value| [2]usize{ value.context.participant.writers.items.len, value.context.participant.readers.items.len },
        };
        try std.testing.expectEqualSlices(usize, &counts, &after);
    }
}
