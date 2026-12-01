//! Subscribe to std_msgs/String on /chatter, like the ROS 2 listener example.
const std = @import("std");
const ros2 = @import("ros2_client");
const msg = ros2.msg;

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var context = try ros2.Context.init(
        allocator,
        ros2.ContextOptions.fromEnvironment(init.minimal.environ),
    );
    defer context.deinit();

    var node = try context.newNode(try ros2.NodeName.init("/", "listener"), .{});
    defer node.deinit();

    var subscription = try node.createSubscription(
        msg.std_msgs.msg.String,
        msg.std_msgs.msg.StringTypeName,
        "/chatter",
        ros2.qos.subscription_default.withDepth(10),
    );
    defer subscription.deinit();

    try node.log(.info, "listener started");
    std.debug.print("listener: waiting on /chatter (domain {d})\n", .{context.domainId()});

    while (true) {
        try context.step(100);
        while (try subscription.takeAlloc(allocator)) |value| {
            defer ros2.ddsz.cdr.freeDecoded(msg.std_msgs.msg.String, &value, allocator);
            std.debug.print("listener: I heard: {s}\n", .{value.data.value});
        }
    }
}
