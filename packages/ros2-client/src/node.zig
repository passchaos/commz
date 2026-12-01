//! A ROS 2 node: a name/namespace on a shared context, plus typed endpoints.
const std = @import("std");
const ddsz = @import("ddsz");
const names = @import("names.zig");
const qos = @import("qos.zig");
const msg = @import("msg.zig");
const time = @import("time.zig");
const pubsub = @import("pubsub.zig");
const context_mod = @import("context.zig");

pub const NodeOptions = struct {
    /// Publish log messages on `/rosout`.
    enable_rosout: bool = true,
    /// Messages below this level are dropped locally.
    log_level: msg.LogLevel = .info,
};

const RosoutPublisher = pubsub.Publisher(msg.rcl_interfaces.msg.Log, msg.rcl_interfaces.msg.LogTypeName);

pub const Node = struct {
    context: *context_mod.Context,
    namespace: []u8,
    base_name: []u8,
    fully_qualified_name: []u8,
    options: NodeOptions,
    rosout: ?RosoutPublisher = null,

    pub fn init(
        context: *context_mod.Context,
        node_name: names.NodeName,
        options: NodeOptions,
    ) !Node {
        const allocator = context.allocator;
        const namespace = try allocator.dupe(u8, node_name.namespace);
        errdefer allocator.free(namespace);
        const base_name = try allocator.dupe(u8, node_name.base_name);
        errdefer allocator.free(base_name);
        const fqn = if (std.mem.eql(u8, node_name.namespace, "/"))
            try std.fmt.allocPrint(allocator, "/{s}", .{node_name.base_name})
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ node_name.namespace, node_name.base_name });
        errdefer allocator.free(fqn);

        var node = Node{
            .context = context,
            .namespace = namespace,
            .base_name = base_name,
            .fully_qualified_name = fqn,
            .options = options,
        };
        errdefer node.deinit();
        if (options.enable_rosout) {
            node.rosout = try RosoutPublisher.init(context.participant, "rt/rosout", qos.rosout);
        }
        return node;
    }

    pub fn deinit(self: *Node) void {
        if (self.rosout) |*publisher| publisher.deinit();
        self.context.allocator.free(self.namespace);
        self.context.allocator.free(self.base_name);
        self.context.allocator.free(self.fully_qualified_name);
        self.* = undefined;
    }

    pub fn nodeName(self: Node) names.NodeName {
        return .{ .namespace = self.namespace, .base_name = self.base_name };
    }

    pub fn fullyQualifiedName(self: Node) []const u8 {
        return self.fully_qualified_name;
    }

    /// Resolve a topic name to its DDS wire name (`rt/...`).
    fn ddsTopicName(self: *Node, topic: []const u8) ![]u8 {
        var name = try names.Name.parse(self.context.allocator, topic);
        defer name.deinit();
        return name.toDdsName(self.context.allocator, "rt", self.nodeName(), "");
    }

    pub fn createPublisher(
        self: *Node,
        comptime T: type,
        comptime type_name: []const u8,
        topic: []const u8,
        profile: qos.QosProfile,
    ) !pubsub.Publisher(T, type_name) {
        const dds_topic = try self.ddsTopicName(topic);
        defer self.context.allocator.free(dds_topic);
        return pubsub.Publisher(T, type_name).init(self.context.participant, dds_topic, profile);
    }

    pub fn createSubscription(
        self: *Node,
        comptime T: type,
        comptime type_name: []const u8,
        topic: []const u8,
        profile: qos.QosProfile,
    ) !pubsub.Subscription(T, type_name) {
        const dds_topic = try self.ddsTopicName(topic);
        defer self.context.allocator.free(dds_topic);
        return pubsub.Subscription(T, type_name).init(self.context.participant, dds_topic, profile);
    }

    /// Wall-clock ROS time.
    pub fn timeNow(self: *Node) time.Time {
        _ = self;
        return time.now();
    }

    /// Publish a log message on `/rosout`, honoring the node's log level.
    pub fn log(self: *Node, level: msg.LogLevel, message: []const u8) !void {
        if (@intFromEnum(level) < @intFromEnum(self.options.log_level)) return;
        const publisher = if (self.rosout) |*value| value else return;
        const stamp = time.now();
        try publisher.publish(.{
            .stamp = .{ .sec = stamp.sec, .nanosec = stamp.nanosec },
            .level = @intFromEnum(level),
            .name = .{ .value = self.fully_qualified_name },
            .msg = .{ .value = message },
            .file = .{ .value = "" },
            .function = .{ .value = "" },
            .line = 0,
        });
    }
};
