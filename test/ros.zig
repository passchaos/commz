//! Optional ROS2 bridge test. Run with `zig build test-ros -Dros=true`.
//! Requires a ROS 2 Jazzy installation and `CYCLONEDDS_URI` cleared (the build
//! step sets it to an empty value).

const std = @import("std");
const commz = @import("commz");
const commz_ros = @import("commz_ros");

test "ros: bridge maps ByteMultiArray to commz and back" {
    var topic = try commz.shm.Topic.create(std.testing.allocator, .{
        .name = "ros/bridge",
        .block_size = 1024,
        .block_count = 16,
        .ring_capacity = 8,
        .qos = .{ .overflow = .block, .history = .keep_all },
    });
    defer topic.deinit();

    const bridge = try commz_ros.Bridge.init(
        std.testing.allocator,
        topic,
        "/commz_bridge_test",
        "commz_bridge_test_node",
    );
    defer bridge.deinit();

    try bridge.publishRos("hello ros");
    var out: [256]u8 = undefined;
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        if (try bridge.takeRosInto(&out)) break;
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expectEqualStrings("hello ros", out[0..9]);

    var publisher = topic.publisher();
    try std.testing.expectEqual(
        commz.shm.PublishResult.published,
        try publisher.publishSlice("hello commz"),
    );
    try std.testing.expectEqual(@as(usize, 1), try bridge.pumpCommzToRos());

    attempts = 0;
    while (attempts < 500) : (attempts += 1) {
        if (try bridge.takeRosInto(&out)) break;
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expectEqualStrings("hello commz", out[0..11]);

    try bridge.publishRos("to commz");
    attempts = 0;
    while (attempts < 500) : (attempts += 1) {
        if (try bridge.pumpRosToCommz() > 0) break;
        commz.platform.sleepNanos(10_000_000);
    }
    var subscriber = topic.subscriber();
    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings("to commz", received.payload);
}

test "ros: Trigger service bridge" {
    const trigger = try commz_ros.service_bridge.TriggerBridge.init(
        std.testing.allocator,
        "/commz_trigger_test",
        "commz_trigger_node",
    );
    defer trigger.deinit();

    try trigger.sendRequest();
    var served = false;
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        if (try trigger.serveOnce()) {
            served = true;
            break;
        }
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expect(served);

    var out: [64]u8 = undefined;
    var written: usize = 0;
    var success: ?bool = null;
    attempts = 0;
    while (attempts < 500) : (attempts += 1) {
        success = try trigger.takeResponse(&out, &written);
        if (success != null) break;
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expect(success != null);
    try std.testing.expect(success.?);
    try std.testing.expectEqualStrings("ok", out[0..written]);
}
