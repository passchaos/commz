//! Optional ROS2 bridge test. Run with `zig build test-ros -Dros=true`.
//! Requires a ROS 2 Jazzy installation and `CYCLONEDDS_URI` cleared (the build
//! step sets it to an empty value).

const std = @import("std");
const commz = @import("commz");
const commz_ros = @import("commz_ros");

test "ros: QoS policy mapping" {
    const qos = commz.core.qos.Qos{
        .reliability = .best_effort,
        .history = .keep_all,
        .durability = .transient_local,
        .liveliness = .manual_by_topic,
        .depth = 4,
        .deadline_ns = 1_000_000,
        .lifespan_ns = 2_000_000,
        .liveliness_lease_ns = 3_000_000,
    };
    const view = commz_ros.qosView(qos);
    try std.testing.expectEqual(commz.core.qos.Reliability.best_effort, view.reliability);
    try std.testing.expectEqual(commz.core.qos.History.keep_all, view.history);
    try std.testing.expectEqual(commz.core.qos.Durability.transient_local, view.durability);
    try std.testing.expectEqual(commz.core.qos.Liveliness.manual_by_topic, view.liveliness);
    try std.testing.expectEqual(@as(usize, 4), view.depth);
    try std.testing.expectEqual(@as(u64, 1_000_000), view.deadline_ns);
    try std.testing.expectEqual(@as(u64, 2_000_000), view.lifespan_ns);
    try std.testing.expectEqual(@as(u64, 3_000_000), view.liveliness_lease_ns);
}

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

test "ros: Fibonacci action goal, feedback and result" {
    const action = try commz_ros.action_bridge.FibonacciActionBridge.init(
        std.testing.allocator,
        "/commz_fibonacci_test",
        "commz_fibonacci_node",
    );
    defer action.deinit();

    var attempts: usize = 0;
    var available = false;
    while (attempts < 500) : (attempts += 1) {
        if (try action.waitForServer(10_000_000)) {
            available = true;
            break;
        }
    }
    try std.testing.expect(available);

    const goal_id = try action.sendGoal(8);

    var accepted: ?commz_ros.action_bridge.AcceptedGoal = null;
    attempts = 0;
    while (attempts < 500) : (attempts += 1) {
        accepted = try action.acceptGoalOnce();
        if (accepted != null) break;
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expect(accepted != null);
    try std.testing.expectEqual(@as(i32, 8), accepted.?.order);
    try std.testing.expectEqualSlices(u8, &goal_id, &accepted.?.goal_id);

    var goal_accepted: ?bool = null;
    attempts = 0;
    while (attempts < 500) : (attempts += 1) {
        goal_accepted = try action.takeGoalResponse();
        if (goal_accepted != null) break;
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expect(goal_accepted != null);
    try std.testing.expect(goal_accepted.?);

    var feedback_out: [commz_ros.action_bridge.max_fibonacci_order]i32 = undefined;
    var feedback: ?commz_ros.action_bridge.Feedback = null;
    attempts = 0;
    while (attempts < 500) : (attempts += 1) {
        feedback = try action.takeFeedback(&feedback_out);
        if (feedback != null) break;
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expect(feedback != null);
    try std.testing.expectEqualSlices(u8, &goal_id, &feedback.?.goal_id);
    try std.testing.expectEqualSlices(
        i32,
        &.{ 0, 1, 1, 2, 3, 5, 8, 13 },
        feedback_out[0..feedback.?.sequence_len],
    );

    try action.requestResult(goal_id);

    var completed = false;
    attempts = 0;
    while (attempts < 500) : (attempts += 1) {
        if (try action.completeGoalOnce()) {
            completed = true;
            break;
        }
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expect(completed);

    var result_out: [commz_ros.action_bridge.max_fibonacci_order]i32 = undefined;
    var result: ?commz_ros.action_bridge.Result = null;
    attempts = 0;
    while (attempts < 500) : (attempts += 1) {
        result = try action.takeResult(&result_out);
        if (result != null) break;
        commz.platform.sleepNanos(10_000_000);
    }
    try std.testing.expect(result != null);
    try std.testing.expectEqual(commz_ros.action_bridge.GoalState.succeeded, result.?.status);
    try std.testing.expectEqualSlices(
        i32,
        &.{ 0, 1, 1, 2, 3, 5, 8, 13 },
        result_out[0..result.?.sequence_len],
    );
}
