//! ROS2 bridge over r2z. This module is built only with `-Dros=true` because it
//! links the ROS 2 client libraries. commz topics map to
//! `std_msgs/msg/ByteMultiArray` payloads.

const std = @import("std");
const r2z = @import("r2z");
const commz = @import("commz");
const topic_mod = commz.shm.topic;

pub const service_bridge = @import("service_bridge.zig");
pub const action_bridge = @import("action_bridge.zig");

pub const Error = error{
    RosUnavailable,
    PayloadTooLarge,
} || r2z.RclError || r2z.RmwError || topic_mod.Error;

pub const Bridge = struct {
    allocator: std.mem.Allocator,
    context: r2z.Context,
    node: r2z.Node,
    ros_publisher: r2z.Publisher,
    ros_subscription: r2z.Subscription,
    topic: *topic_mod.Topic,
    commz_publisher: topic_mod.Publisher,
    commz_subscriber: topic_mod.Subscriber,

    pub fn init(
        allocator: std.mem.Allocator,
        topic: *topic_mod.Topic,
        ros_topic_name: [:0]const u8,
        node_name: [:0]const u8,
    ) Error!*Bridge {
        const bridge = try allocator.create(Bridge);
        errdefer allocator.destroy(bridge);

        bridge.context = try r2z.Context.initDefault();
        errdefer bridge.context.deinit();

        bridge.node = try r2z.Node.init(&bridge.context, node_name, "");
        errdefer bridge.node.deinit();

        bridge.ros_publisher = try bridge.node.createPublisher(
            r2z.stdByteMultiArrayTypeSupport(),
            ros_topic_name,
        );
        errdefer bridge.ros_publisher.deinit();

        bridge.ros_subscription = try bridge.node.createSubscription(
            r2z.stdByteMultiArrayTypeSupport(),
            ros_topic_name,
        );
        errdefer bridge.ros_subscription.deinit();

        bridge.topic = topic;
        bridge.commz_publisher = topic.publisher();
        bridge.commz_subscriber = topic.subscriber();
        bridge.allocator = allocator;
        return bridge;
    }

    pub fn deinit(self: *Bridge) void {
        self.ros_subscription.deinit();
        self.ros_publisher.deinit();
        self.node.deinit();
        self.context.deinit();
        self.allocator.destroy(self);
    }

    /// Publish a raw payload to ROS as a ByteMultiArray.
    pub fn publishRos(self: *Bridge, payload: []const u8) Error!void {
        var message = try r2z.ByteMultiArrayMsg.init();
        defer message.deinit();
        try message.assignData(payload);
        try self.ros_publisher.publish(&message);
    }

    /// Take one ROS message into `out`. Returns false when none is available.
    pub fn takeRosInto(self: *Bridge, out: []u8) Error!bool {
        var message = try r2z.ByteMultiArrayMsg.init();
        defer message.deinit();
        if (!try self.ros_subscription.take(&message)) return false;
        const payload = message.data();
        if (payload.len > out.len) return error.PayloadTooLarge;
        @memcpy(out[0..payload.len], payload);
        return true;
    }

    /// Publish one commz sample to ROS.
    pub fn pumpCommzToRos(self: *Bridge) Error!usize {
        var sample = (try self.commz_subscriber.take()) orelse return 0;
        defer sample.release();
        try self.publishRos(sample.payload);
        return 1;
    }

    /// Take one ROS message and publish it to the commz topic.
    pub fn pumpRosToCommz(self: *Bridge) Error!usize {
        var message = try r2z.ByteMultiArrayMsg.init();
        defer message.deinit();
        if (!try self.ros_subscription.take(&message)) return 0;
        const result = try self.commz_publisher.publishSlice(message.data());
        return switch (result) {
            .published, .dropped_oldest => 1,
            else => 0,
        };
    }

    pub fn pumpOnce(self: *Bridge) Error!usize {
        return (try self.pumpRosToCommz()) + (try self.pumpCommzToRos());
    }
};
