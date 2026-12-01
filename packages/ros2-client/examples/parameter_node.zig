//! A node with ROS 2 parameter services and three declared parameters.
//!
//! ```sh
//! ros2 param list /parameter_node
//! ros2 param get /parameter_node gain
//! ros2 param set /parameter_node gain 2.5
//! ros2 param describe /parameter_node name
//! ```
const std = @import("std");
const ros2 = @import("ros2_client");

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var context = try ros2.Context.init(
        allocator,
        ros2.ContextOptions.fromEnvironment(init.minimal.environ),
    );
    defer context.deinit();

    var node = try context.newNode(try ros2.NodeName.init("/", "parameter_node"), .{});
    defer node.deinit();

    try node.declareParameter("gain", .{ .double = 1.5 });
    try node.declareParameter("label", .{ .string = "zig" });
    try node.declareParameter("enabled", .{ .boolean = true });
    try node.declareParameter("counts", .{ .integer_array = &.{ 1, 2, 3 } });

    std.debug.print(
        "parameter_node: serving parameter services on /parameter_node (domain {d})\n",
        .{context.domainId()},
    );
    while (true) {
        try node.spinOnce(1000);
    }
}
