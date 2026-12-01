//! Publish std_msgs/String on /chatter, like the ROS 2 talker example.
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

    var node = try context.newNode(try ros2.NodeName.init("/", "talker"), .{});
    defer node.deinit();

    var publisher = try node.createPublisher(
        msg.std_msgs.msg.String,
        msg.std_msgs.msg.StringTypeName,
        "/chatter",
        ros2.qos.publisher_default.withDepth(10),
    );
    defer publisher.deinit();

    try node.log(.info, "talker started");
    std.debug.print("talker: publishing on /chatter (domain {d})\n", .{context.domainId()});

    var count: u32 = 0;
    while (true) {
        var buffer: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "Hello, world! {d}", .{count});
        try publisher.publish(.{ .data = .{ .value = text } });
        count += 1;
        ros2.ddsz.transport.sleepMs(100);
    }
}
