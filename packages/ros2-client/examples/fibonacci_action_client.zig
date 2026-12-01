//! Call example_interfaces/action/Fibonacci on /fibonacci.
//!
//! Set `ROS2_SERVICE_MAPPING=cyclone` for `rmw_cyclonedds_cpp`.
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
const Client = ros2.action.Client(Goal, Result, Feedback, action_type);

fn mappingFromEnvironment(environ: std.process.Environ) ros2.ServiceMapping {
    const text = environ.getPosix("ROS2_SERVICE_MAPPING") orelse return .enhanced;
    if (std.mem.eql(u8, text, "cyclone") or std.mem.eql(u8, text, "cyclonedds")) return .cyclone;
    if (std.mem.eql(u8, text, "basic")) return .basic;
    return .enhanced;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var context = try ros2.Context.init(
        allocator,
        ros2.ContextOptions.fromEnvironment(init.minimal.environ),
    );
    defer context.deinit();

    var node = try context.newNode(try ros2.NodeName.init("/", "fibonacci_action_client"), .{});
    defer node.deinit();

    var client = try Client.init(&node, "/fibonacci", .{
        .mapping = mappingFromEnvironment(init.minimal.environ),
    });
    defer client.deinit();

    const goal = try client.sendGoal(.{ .order = 10 }, 5000);
    if (!goal.accepted) return error.GoalRejected;
    std.debug.print("goal accepted: {any}\n", .{goal.goal_id.uuid});

    const response = try client.requestResult(goal.goal_id, 5000);
    defer ros2.ddsz.cdr.freeDecoded(@TypeOf(response), &response, allocator);
    std.debug.print("result status={d} sequence=", .{response.status});
    for (response.result.sequence, 0..) |value, i| {
        if (i != 0) std.debug.print(",", .{});
        std.debug.print("{d}", .{value});
    }
    std.debug.print("\n", .{});
}
