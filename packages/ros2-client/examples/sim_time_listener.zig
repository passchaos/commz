//! Print `Node.timeNow()` while honoring `/clock` simulation time.
const std = @import("std");
const ros2 = @import("ros2_client");

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var context = try ros2.Context.init(
        allocator,
        ros2.ContextOptions.fromEnvironment(init.minimal.environ),
    );
    defer context.deinit();

    var node = try context.newNode(try ros2.NodeName.init("/", "sim_time_listener"), .{});
    defer node.deinit();
    try node.setParameter("use_sim_time", .{ .boolean = true });

    std.debug.print("sim_time_listener: waiting for /clock (domain {d})\n", .{context.domainId()});
    while (true) {
        try node.spinOnce(1000);
        const now = node.timeNow();
        std.debug.print("time: {d}.{d:0>9}\n", .{ now.sec, now.nanosec });
    }
}
