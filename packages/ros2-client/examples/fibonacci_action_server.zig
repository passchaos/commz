//! Serve example_interfaces/action/Fibonacci on /fibonacci.
const std = @import("std");
const ros2 = @import("ros2_client");

const Goal = struct {
    order: i32 = 0,
};
const Result = struct {
    sequence: []const i32 = &.{},
};
const Feedback = struct {
    sequence: []const i32 = &.{},
};

const action_type = ros2.ActionTypeName{
    .package = "example_interfaces",
    .name = "Fibonacci",
};
const Server = ros2.action.Server(Goal, Result, Feedback, action_type);

fn fibonacci(order: i32, buffer: []i32) []const i32 {
    const n: usize = if (order <= 0) 0 else @min(@as(usize, @intCast(order)), buffer.len);
    if (n == 0) return buffer[0..0];
    buffer[0] = 0;
    if (n > 1) buffer[1] = 1;
    var i: usize = 2;
    while (i < n) : (i += 1) buffer[i] = buffer[i - 1] + buffer[i - 2];
    return buffer[0..n];
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var context = try ros2.Context.init(
        allocator,
        ros2.ContextOptions.fromEnvironment(init.minimal.environ),
    );
    defer context.deinit();

    var node = try context.newNode(try ros2.NodeName.init("/", "fibonacci_action_server"), .{});
    defer node.deinit();

    var server = try Server.init(&node, "/fibonacci", .{});
    defer server.deinit();

    std.debug.print("fibonacci_action_server: serving /fibonacci (domain {d})\n", .{context.domainId()});

    var buffer: [64]i32 = undefined;
    while (true) {
        if (try server.receiveGoal()) |goal| {
            var new_goal = goal;
            defer new_goal.deinit(allocator);
            try server.sendGoalResponse(new_goal.request_id, true);
            const stamp = ros2.time.now();
            try server.publishStatus(.{ .status_list = &.{.{
                .goal_info = .{ .goal_id = new_goal.goal_id, .stamp = .{ .sec = stamp.sec, .nanosec = stamp.nanosec } },
                .status = ros2.action.GoalStatusEnum.executing,
            }} });
            const sequence = fibonacci(new_goal.goal.order, &buffer);
            try server.publishFeedback(new_goal.goal_id, .{ .sequence = sequence });
            std.debug.print("executing goal order={d}\n", .{new_goal.goal.order});

            const deadline = ros2.ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
            var last_feedback = ros2.ddsz.rtps.types.monotonicNanos();
            var done = false;
            while (!done and ros2.ddsz.rtps.types.monotonicNanos() < deadline) {
                const now = ros2.ddsz.rtps.types.monotonicNanos();
                if (now - last_feedback >= 20 * std.time.ns_per_ms) {
                    last_feedback = now;
                    try server.publishFeedback(new_goal.goal_id, .{ .sequence = sequence });
                }
                if (try server.receiveResultRequest()) |request| {
                    if (request.goal_id.eql(new_goal.goal_id)) {
                        try server.sendResult(request.request_id, ros2.action.GoalStatusEnum.succeeded, .{ .sequence = sequence });
                        done = true;
                    }
                }
                if (try server.receiveCancelRequest()) |cancel| {
                    try server.sendCancelResponse(cancel.request_id, .{
                        .return_code = ros2.action.CancelReturnCode.rejected,
                    });
                }
                try node.spinOnce(10);
            }
        }
        try node.spinOnce(10);
    }
}
