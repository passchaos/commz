const std = @import("std");
const ddsz = @import("ddsz");
const gen = @import("generated");

test "generated messages expose defaults, constants and type names" {
    var pose = gen.demo_msgs.msg.Pose{ .x = 1.0 };
    try std.testing.expectEqual(@as(f64, 1.0), pose.x);
    try std.testing.expectEqual(@as(f64, 1.5), pose.y);
    try std.testing.expectEqualStrings("origin", pose.label.value);
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, &pose.counts);
    try std.testing.expectEqual(@as(u8, 1), gen.demo_msgs.msg.Pose.STATUS_READY);
    try std.testing.expectEqualStrings("demo_msgs::msg::dds_::Pose_", gen.demo_msgs.msg.PoseTypeName);

    var stamped = gen.demo_msgs.msg.StampedPose{
        .header = .{
            .stamp = .{ .sec = 10, .nanosec = 20 },
            .frame_id = .{ .value = "map" },
        },
        .pose = pose,
        .points = &.{.{ .x = 1, .y = 2, .z = 3 }},
    };
    stamped.pose.x = 4.0;
    try std.testing.expectEqualStrings("map", stamped.header.frame_id.value);
    try std.testing.expectEqual(@as(usize, 1), stamped.points.len);

    const keywords = gen.demo_msgs.msg.Keywords{ .type_ = 7, .error_ = .{ .value = "ok" } };
    try std.testing.expectEqual(@as(i32, 7), keywords.type_);
    try std.testing.expectEqualStrings("ok", keywords.error_.value);

    const empty = gen.demo_msgs.msg.Empty{ .structure_needs_at_least_one_member = 0 };
    try std.testing.expectEqual(@as(u8, 0), empty.structure_needs_at_least_one_member);

    const request = gen.demo_msgs.srv.Add.Request{ .a = 2, .b = 3 };
    try std.testing.expectEqual(@as(i64, 2), request.a);
    try std.testing.expectEqualStrings("demo_msgs::srv::dds_::Add_Request_", gen.demo_msgs.srv.Add_RequestTypeName);
    try std.testing.expectEqualStrings("demo_msgs/srv/Add", gen.demo_msgs.srv.Add.ros_interface_name);

    const goal = gen.demo_msgs.action.Count.Goal{ .target = 5 };
    const send_goal = gen.demo_msgs.action.Count.SendGoalRequest{
        .goal_id = .{ .uuid = [_]u8{0} ** 16 },
        .goal = goal,
    };
    try std.testing.expectEqual(@as(i32, 5), send_goal.goal.target);
    try std.testing.expectEqualStrings("demo_msgs::action::dds_::Count_SendGoal_Request_", gen.demo_msgs.action.Count_SendGoal_RequestTypeName);
    try std.testing.expectEqualStrings("demo_msgs/action/Count", gen.demo_msgs.action.Count.ros_interface_name);
}

test "generated std_msgs/String CDR bytes match ROS 2" {
    const allocator = std.testing.allocator;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    _ = try ddsz.cdr.beginEncapsulated(allocator, &buffer, .cdr_le);
    var encoder = ddsz.cdr.Encoder.init(allocator, &buffer, .little);
    try encoder.write(gen.std_msgs.msg.String{ .data = .{ .value = "hello" } });
    try std.testing.expectEqualSlices(u8, &.{ 6, 0, 0, 0, 'h', 'e', 'l', 'l', 'o', 0 }, buffer.items[4..]);

    var decoder = ddsz.cdr.Decoder.init(buffer.items[4..], .little);
    const decoded = try ddsz.cdr.decodeAlloc(&decoder, gen.std_msgs.msg.String, allocator);
    defer ddsz.cdr.freeDecoded(gen.std_msgs.msg.String, &decoded, allocator);
    try std.testing.expectEqualStrings("hello", decoded.data.value);
}

test "generated Pose round-trips through CDR" {
    const allocator = std.testing.allocator;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    _ = try ddsz.cdr.beginEncapsulated(allocator, &buffer, .cdr_le);
    var encoder = ddsz.cdr.Encoder.init(allocator, &buffer, .little);
    const pose = gen.demo_msgs.msg.Pose{ .x = 1.25 };
    try encoder.write(pose);

    var decoder = ddsz.cdr.Decoder.init(buffer.items[4..], .little);
    const decoded = try ddsz.cdr.decodeAlloc(&decoder, gen.demo_msgs.msg.Pose, allocator);
    defer ddsz.cdr.freeDecoded(gen.demo_msgs.msg.Pose, &decoded, allocator);
    try std.testing.expectEqual(@as(f64, 1.25), decoded.x);
    try std.testing.expectEqual(@as(f64, 1.5), decoded.y);
    try std.testing.expectEqualStrings("origin", decoded.label.value);
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, &decoded.counts);
}
