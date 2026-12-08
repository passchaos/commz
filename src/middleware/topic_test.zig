const std = @import("std");
const middleware = @import("../middleware.zig");

test "middleware: native loan, foreign rejection, held views and cancellation" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var mw = try middleware.Middleware.init(failing.allocator(), .{});
    defer mw.deinit();
    var a = try mw.createRawTopic(.{ .name = "mw-loan-a", .block_count = 4, .ring_capacity = 4, .max_subscribers = 2, .inline_max_bytes = 32 });
    defer a.deinit();
    var b = try mw.createRawTopic(.{ .name = "mw-loan-b", .block_count = 4, .ring_capacity = 4, .max_subscribers = 2 });
    defer b.deinit();
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    var loan = try a.loan(64);
    defer loan.discard();
    @memset(loan.payload[0..64], 0x5a);
    const pointer = loan.payload.ptr;
    try std.testing.expectError(error.ForeignLoan, b.publishLoan(&loan, 64));
    try std.testing.expectError(error.PayloadTooLarge, a.publishLoan(&loan, loan.payload.len + 1));
    try a.publishLoan(&loan, 64);
    try std.testing.expectError(error.InvalidState, a.publishLoan(&loan, 64));
    var held = (try a.takeView()).?;
    defer held.release();
    try std.testing.expectEqual(@intFromPtr(pointer), @intFromPtr(held.payload().ptr));
    try a.publish("one");
    var first = (try a.takeView()).?;
    defer first.release();
    try a.publish("two");
    var second = (try a.takeView()).?;
    defer second.release();
    try std.testing.expectEqualStrings("one", first.payload());
    try std.testing.expectEqualStrings("two", second.payload());
    for (held.payload()) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
    held.release();
    held.release();
    try std.testing.expectEqual(@as(usize, 0), held.payload().len);
    for (0..32) |_| {
        var cancelled = try a.loan(64);
        cancelled.discard();
        cancelled.discard();
    }
    try std.testing.expect(!failing.has_induced_failure);
}

test "middleware: mixed large and inline batches survive subsequent takes" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var mw = try middleware.Middleware.init(failing.allocator(), .{});
    defer mw.deinit();
    var topic = try mw.createRawTopic(.{
        .name = "mw-mixed-batch",
        .block_count = 128,
        .ring_capacity = 128,
        .max_subscribers = 2,
        .inline_max_bytes = 32,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    const large = [_]u8{0xa5} ** 96;
    var payloads: [80][]const u8 = undefined;
    for (&payloads, 0..) |*payload, index| payload.* = if (index % 2 == 0) "small" else &large;
    var views: [80]middleware.ReceivedView = undefined;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    for (0..8) |_| {
        try std.testing.expectEqual(payloads.len, try topic.publishBatch(&payloads));
        const count = try topic.takeBatch(&views);
        defer for (views[0..count]) |*view| view.release();
        try std.testing.expectEqual(payloads.len, count);
        try topic.publish("later");
        var later = (try topic.takeView()).?;
        later.release();
        for (payloads, views[0..count]) |expected, *view| try std.testing.expectEqualSlices(u8, expected, view.payload());
    }
    try std.testing.expect(!failing.has_induced_failure);
}

test "middleware: DDS and ROS 2 heap loans and batch views round trip" {
    inline for (.{ middleware.BackendKind.dds, middleware.BackendKind.ros2 }) |backend| {
        var mw = try middleware.Middleware.init(std.testing.allocator, .{
            .backend = backend,
            .domain_id = if (backend == .dds) 193 else 194,
            .node_name = "mw_loan_roundtrip",
            .dds_local_ipc = false,
        });
        defer mw.deinit();
        var topic = try mw.createRawTopic(.{
            .name = "/mw/loan/roundtrip",
            .qos = .{ .reliability = .best_effort, .history = .keep_all },
        });
        defer topic.deinit();
        try std.testing.expect((try topic.tryLoan(4)) == null);
        var loan = try topic.loan(4);
        defer loan.discard();
        @memcpy(loan.payload[0..4], "loan");
        try topic.publishLoan(&loan, 4);
        var received = (try topic.takeView()) orelse return error.NoSample;
        defer received.release();
        try std.testing.expectEqualStrings("loan", received.payload());
        try std.testing.expect(received.info.publisher_gid != null);
        try std.testing.expect(received.info.sequence_number != null);
        const records = [_][]const u8{ "abcd", "efgh", "ijkl", "mnop" };
        try std.testing.expectEqual(records.len, try topic.publishBatch(&records));
        var views: [4]middleware.ReceivedView = undefined;
        const count = try topic.takeBatch(&views);
        defer for (views[0..count]) |*view| view.release();
        try std.testing.expectEqual(records.len, count);
        for (records, views[0..count]) |expected, *view| try std.testing.expectEqualStrings(expected, view.payload());
        try std.testing.expectEqualStrings("loan", received.payload());
        var discarded = try topic.loan(4);
        discarded.discard();
        discarded.discard();
    }
}

test "middleware: fixed typed native publish and take do not allocate" {
    const Message = struct { id: u32, value: u64 };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var mw = try middleware.Middleware.init(failing.allocator(), .{});
    defer mw.deinit();
    var topic = try mw.createTypedTopic(Message, .{ .name = "mw-typed-native", .block_count = 4, .max_subscribers = 2 });
    defer topic.deinit();
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    for (0..32) |index| {
        try topic.publish(.{ .id = @intCast(index), .value = index * 3 });
        const value = (try topic.take()).?;
        try std.testing.expectEqual(@as(u32, @intCast(index)), value.id);
        try std.testing.expectEqual(@as(u64, index * 3), value.value);
    }
    try std.testing.expectEqual(@as(usize, 0), topic.encoding_buffer.capacity);
    try std.testing.expect(!failing.has_induced_failure);
}
