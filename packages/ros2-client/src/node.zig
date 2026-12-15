//! A ROS 2 node: a name/namespace on a shared context, plus typed endpoints.
const std = @import("std");
const ddsz = @import("ddsz");
const graph = @import("graph.zig");
const names = @import("names.zig");
const qos = @import("qos.zig");
const msg = @import("msg.zig");
const time = @import("time.zig");
const parameters = @import("parameters.zig");
const pubsub = @import("pubsub.zig");
const service = @import("service.zig");
const context_mod = @import("context.zig");

pub const NodeOptions = struct {
    /// Publish log messages on `/rosout`.
    enable_rosout: bool = true,
    /// Messages below this level are dropped locally.
    log_level: msg.LogLevel = .info,
    /// Create the six standard parameter services for this node.
    start_parameter_services: bool = true,
    /// Allow setting parameters that were not declared first.
    allow_undeclared_parameters: bool = false,
    /// Subscribe to `/clock` for simulation time.
    enable_clock: bool = true,
    /// Subscribe to `/rosout` so this node can read other nodes' logs.
    enable_rosout_reading: bool = false,
    /// Parameters declared during node construction.
    declared_parameters: []const parameters.Parameter = &.{},
};

const RosoutPublisher = pubsub.Publisher(msg.rcl_interfaces.msg.Log, msg.rcl_interfaces.msg.LogTypeName);
const RosoutSubscription = pubsub.Subscription(msg.rcl_interfaces.msg.Log, msg.rcl_interfaces.msg.LogTypeName);

pub const Node = struct {
    context: *context_mod.Context,
    namespace: []u8,
    base_name: []u8,
    fully_qualified_name: []u8,
    options: NodeOptions,
    rosout: ?RosoutPublisher = null,
    rosout_subscription: ?RosoutSubscription = null,
    registered: bool = false,
    /// Heap-allocated so parameter services keep a stable pointer when the
    /// `Node` value moves.
    parameter_state: *parameters.State,
    parameter_services: ?*parameters.Services = null,
    clock: ?pubsub.Subscription(msg.rosgraph_msgs.msg.Clock, msg.rosgraph_msgs.msg.ClockTypeName) = null,
    /// Latest `/clock` value. Only used when `use_sim_time` is true.
    sim_time: time.Time = .{},
    /// Endpoint GIDs advertised on `ros_discovery_info`.
    discovery: *graph.NodeDiscovery,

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

        const parameter_state = try allocator.create(parameters.State);
        parameter_state.* = parameters.State.init(
            allocator,
            context.participant,
            fqn,
            options.allow_undeclared_parameters,
            &context.local_graph,
        ) catch |err| {
            allocator.destroy(parameter_state);
            return err;
        };

        const discovery = try allocator.create(graph.NodeDiscovery);
        discovery.* = graph.NodeDiscovery.init(allocator, fqn) catch |err| {
            allocator.destroy(discovery);
            return err;
        };

        for (options.declared_parameters) |parameter| {
            parameter_state.declare(parameter.name, parameter.value) catch |err| switch (err) {
                error.AlreadyDeclared => {},
                else => return err,
            };
        }

        var node = Node{
            .context = context,
            .namespace = namespace,
            .base_name = base_name,
            .fully_qualified_name = fqn,
            .options = options,
            .parameter_state = parameter_state,
            .discovery = discovery,
        };
        errdefer node.deinit();
        try context.local_graph.registerNode(fqn);
        node.registered = true;
        context.registerNodeDiscovery(discovery);
        if (options.start_parameter_services) {
            const services = try allocator.create(parameters.Services);
            services.* = parameters.Services.init(context.participant, parameter_state) catch |err| {
                allocator.destroy(services);
                return err;
            };
            node.parameter_services = services;
        }
        if (options.enable_rosout) {
            node.rosout = try RosoutPublisher.initRegistered(
                context.participant,
                "rt/rosout",
                qos.rosout,
                &context.local_graph,
            );
        }
        if (options.enable_clock) {
            node.clock = try node.createSubscription(
                msg.rosgraph_msgs.msg.Clock,
                msg.rosgraph_msgs.msg.ClockTypeName,
                "/clock",
                qos.subscription_default,
            );
        }
        if (options.enable_rosout_reading) {
            node.rosout_subscription = try node.createSubscription(
                msg.rcl_interfaces.msg.Log,
                msg.rcl_interfaces.msg.LogTypeName,
                "/rosout",
                qos.rosout,
            );
        }
        node.collectBuiltinGids();
        context.publishDiscovery();
        return node;
    }

    pub fn deinit(self: *Node) void {
        if (self.clock) |*clock| clock.deinit();
        if (self.rosout_subscription) |*subscription| subscription.deinit();
        if (self.parameter_services) |services| {
            services.deinit();
            self.context.allocator.destroy(services);
        }
        self.parameter_state.deinit();
        self.context.allocator.destroy(self.parameter_state);
        if (self.rosout) |*publisher| publisher.deinit();
        if (self.registered) {
            self.context.unregisterNodeDiscovery(self.fully_qualified_name);
            self.context.local_graph.unregisterNode(self.fully_qualified_name);
        }
        self.discovery.deinit(self.context.allocator);
        self.context.allocator.destroy(self.discovery);
        self.context.allocator.free(self.namespace);
        self.context.allocator.free(self.base_name);
        self.context.allocator.free(self.fully_qualified_name);
        self.* = undefined;
    }

    fn collectBuiltinGids(self: *Node) void {
        if (self.parameter_state.events) |*events| {
            self.addDiscoveryWriter(events.writer.local.guid.toBytes());
        }
        if (self.parameter_services) |services| {
            self.addDiscoveryReader(services.get_parameters.request_reader.guid.toBytes());
            self.addDiscoveryWriter(services.get_parameters.reply_writer.guid.toBytes());
            self.addDiscoveryReader(services.get_parameter_types.request_reader.guid.toBytes());
            self.addDiscoveryWriter(services.get_parameter_types.reply_writer.guid.toBytes());
            self.addDiscoveryReader(services.set_parameters.request_reader.guid.toBytes());
            self.addDiscoveryWriter(services.set_parameters.reply_writer.guid.toBytes());
            self.addDiscoveryReader(services.set_parameters_atomically.request_reader.guid.toBytes());
            self.addDiscoveryWriter(services.set_parameters_atomically.reply_writer.guid.toBytes());
            self.addDiscoveryReader(services.list_parameters.request_reader.guid.toBytes());
            self.addDiscoveryWriter(services.list_parameters.reply_writer.guid.toBytes());
            self.addDiscoveryReader(services.describe_parameters.request_reader.guid.toBytes());
            self.addDiscoveryWriter(services.describe_parameters.reply_writer.guid.toBytes());
        }
        if (self.rosout) |*publisher| {
            self.addDiscoveryWriter(publisher.writer.local.guid.toBytes());
        }
        if (self.clock) |*subscription| {
            self.addDiscoveryReader(subscription.reader.local.guid.toBytes());
        }
        if (self.rosout_subscription) |*subscription| {
            self.addDiscoveryReader(subscription.reader.local.guid.toBytes());
        }
    }

    fn addDiscoveryReader(self: *Node, guid: [16]u8) void {
        self.discovery.addReader(self.context.allocator, guid) catch {};
    }

    fn addDiscoveryWriter(self: *Node, guid: [16]u8) void {
        self.discovery.addWriter(self.context.allocator, guid) catch {};
    }

    pub fn nodeName(self: Node) names.NodeName {
        return .{ .namespace = self.namespace, .base_name = self.base_name };
    }

    pub fn fullyQualifiedName(self: Node) []const u8 {
        return self.fully_qualified_name;
    }

    /// Resolve a topic name to its DDS wire name. The caller frees the result
    /// with the context allocator.
    pub fn ddsTopicName(self: *Node, topic: []const u8) ![]u8 {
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
        return pubsub.Publisher(T, type_name).initRegistered(
            self.context.participant,
            dds_topic,
            profile,
            &self.context.local_graph,
        );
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
        return pubsub.Subscription(T, type_name).initRegistered(
            self.context.participant,
            dds_topic,
            profile,
            &self.context.local_graph,
        );
    }

    /// Create a typed service client for `service_name`. The service is
    /// resolved against the node namespace like a topic.
    pub fn createClient(
        self: *Node,
        comptime Req: type,
        comptime Resp: type,
        service_name: []const u8,
        service_type: names.ServiceTypeName,
        options: service.ClientOptions,
    ) !service.Client(Req, Resp) {
        const allocator = self.context.allocator;
        const request_type = try service_type.requestTypeName(allocator);
        defer allocator.free(request_type);
        const reply_type = try service_type.responseTypeName(allocator);
        defer allocator.free(reply_type);
        return self.createClientTyped(Req, Resp, service_name, request_type, reply_type, options);
    }

    /// Create a service client with explicit DDS request/reply type names.
    /// Used by actions, whose generated service types do not follow the
    /// `pkg::srv::dds_::Name_Request_` pattern.
    pub fn createClientTyped(
        self: *Node,
        comptime Req: type,
        comptime Resp: type,
        service_name: []const u8,
        request_type: []const u8,
        reply_type: []const u8,
        options: service.ClientOptions,
    ) !service.Client(Req, Resp) {
        const allocator = self.context.allocator;
        var name = try names.Name.parse(allocator, service_name);
        defer name.deinit();
        const request_topic = try name.toDdsName(allocator, "rq", self.nodeName(), "Request");
        defer allocator.free(request_topic);
        const reply_topic = try name.toDdsName(allocator, "rr", self.nodeName(), "Reply");
        defer allocator.free(reply_topic);
        return service.Client(Req, Resp).init(
            self.context.participant,
            request_topic,
            reply_topic,
            request_type,
            reply_type,
            options,
        );
    }

    /// Create a typed service server for `service_name`.
    pub fn createServer(
        self: *Node,
        comptime Req: type,
        comptime Resp: type,
        service_name: []const u8,
        service_type: names.ServiceTypeName,
        options: service.ServerOptions,
    ) !service.Server(Req, Resp) {
        const allocator = self.context.allocator;
        const request_type = try service_type.requestTypeName(allocator);
        defer allocator.free(request_type);
        const reply_type = try service_type.responseTypeName(allocator);
        defer allocator.free(reply_type);
        return self.createServerTyped(Req, Resp, service_name, request_type, reply_type, options);
    }

    /// Create a service server with explicit DDS request/reply type names.
    pub fn createServerTyped(
        self: *Node,
        comptime Req: type,
        comptime Resp: type,
        service_name: []const u8,
        request_type: []const u8,
        reply_type: []const u8,
        options: service.ServerOptions,
    ) !service.Server(Req, Resp) {
        const allocator = self.context.allocator;
        var name = try names.Name.parse(allocator, service_name);
        defer name.deinit();
        const request_topic = try name.toDdsName(allocator, "rq", self.nodeName(), "Request");
        defer allocator.free(request_topic);
        const reply_topic = try name.toDdsName(allocator, "rr", self.nodeName(), "Reply");
        defer allocator.free(reply_topic);
        return service.Server(Req, Resp).init(
            self.context.participant,
            request_topic,
            reply_topic,
            request_type,
            reply_type,
            options,
        );
    }

    /// Number of publishers visible on `topic` (local plus discovered).
    pub fn publisherCount(self: *Node, topic: []const u8) usize {
        return self.endpointCount(topic, true);
    }

    /// Number of subscriptions visible on `topic` (local plus discovered).
    pub fn subscriptionCount(self: *Node, topic: []const u8) usize {
        return self.endpointCount(topic, false);
    }

    fn endpointCount(self: *Node, topic: []const u8, publishers: bool) usize {
        const allocator = self.context.allocator;
        var name = names.Name.parse(allocator, topic) catch return 0;
        defer name.deinit();
        const resolved = name.resolve(allocator, self.nodeName()) catch return 0;
        defer allocator.free(resolved);
        return self.context.endpointCount(resolved, publishers);
    }

    /// Declare a parameter. Declaring an existing name fails with
    /// `error.AlreadyDeclared`.
    pub fn declareParameter(self: *Node, name: []const u8, value: parameters.Value) !void {
        return self.parameter_state.declare(name, value);
    }

    /// Set a declared parameter (or an undeclared one when
    /// `allow_undeclared_parameters` is enabled). `.not_set` deletes it.
    pub fn setParameter(self: *Node, name: []const u8, value: parameters.Value) !void {
        return self.parameter_state.set(name, value);
    }

    /// Read a parameter. The returned slices borrow node storage.
    pub fn getParameter(self: *Node, name: []const u8) ?parameters.Value {
        const raw = self.parameter_state.get(name) orelse return null;
        return parameters.Value.fromRaw(raw.*);
    }

    pub fn hasParameter(self: *Node, name: []const u8) bool {
        return self.parameter_state.contains(name);
    }

    pub fn undeclareParameter(self: *Node, name: []const u8) void {
        self.parameter_state.undeclare(name);
    }

    /// Parameter names matching any prefix (`prefixes.len == 0` lists all).
    /// Release with `freeParameterNames`.
    pub fn listParameters(
        self: *Node,
        allocator: std.mem.Allocator,
        prefixes: []const []const u8,
    ) ![][]u8 {
        return self.parameter_state.list(allocator, prefixes);
    }

    pub fn freeParameterNames(allocator: std.mem.Allocator, parameter_names: [][]u8) void {
        for (parameter_names) |name| allocator.free(name);
        allocator.free(parameter_names);
    }

    /// True when the `use_sim_time` parameter is set.
    pub fn useSimTime(self: *Node) bool {
        return self.parameter_state.use_sim_time;
    }

    pub fn allowUndeclaredParameters(self: *Node) bool {
        return self.parameter_state.allow_undeclared;
    }

    /// Serve at most one queued parameter request across the six parameter
    /// services. Returns false when no request was pending.
    pub fn pollParameterServices(self: *Node) !bool {
        const services = self.parameter_services orelse return false;
        return services.poll();
    }

    /// Poll parameter services until `timeout_ms` expires, stepping the DDS
    /// event loop while idle. `timeout_ms == 0` performs one non-blocking
    /// poll.
    pub fn spinOnce(self: *Node, timeout_ms: i32) !void {
        const deadline = if (timeout_ms < 0)
            std.math.maxInt(i64)
        else
            ddsz.rtps.types.monotonicNanos() + @as(i64, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            _ = try self.pollClock();
            if (try self.pollParameterServices()) continue;
            const now = ddsz.rtps.types.monotonicNanos();
            if (now >= deadline) return;
            const remaining_ns = deadline - now;
            const wait_ms: i32 = @intCast(@min(@divTrunc(remaining_ns, std.time.ns_per_ms), 5));
            try self.context.step(@max(wait_ms, 1));
        }
    }

    /// Current ROS time: the latest `/clock` value when `use_sim_time` is
    /// set, otherwise the wall clock.
    pub fn timeNow(self: *Node) time.Time {
        if (self.parameter_state.use_sim_time) return self.sim_time;
        return time.now();
    }

    /// Wall-clock time regardless of `use_sim_time`.
    pub fn timeNowNotSimulated(self: *Node) time.Time {
        _ = self;
        return time.now();
    }

    /// Latest value received on `/clock`.
    pub fn simTime(self: *Node) time.Time {
        return self.sim_time;
    }

    /// Update the simulation clock without a `/clock` message (tests or a
    /// custom clock source).
    pub fn setSimTime(self: *Node, value: time.Time) void {
        self.sim_time = value;
    }

    /// Drain queued `/clock` samples. Returns true when the clock advanced.
    pub fn pollClock(self: *Node) !bool {
        const clock = if (self.clock) |*value| value else return false;
        var updated = false;
        var sample: msg.rosgraph_msgs.msg.Clock = .{};
        while (try clock.take(&sample)) {
            self.sim_time = .{ .sec = sample.clock.sec, .nanosec = sample.clock.nanosec };
            updated = true;
        }
        return updated;
    }

    /// Take one `/rosout` log message. The returned value owns its strings;
    /// release them with `ddsz.cdr.freeDecoded(Log, &log, allocator)`.
    pub fn takeLog(self: *Node) !?msg.rcl_interfaces.msg.Log {
        const subscription = if (self.rosout_subscription) |*value| value else return null;
        const sample = (try subscription.takeAllocWithInfo(self.context.allocator)) orelse return null;
        return sample.value;
    }

    /// Publish a log message on `/rosout`, honoring the node's log level.
    pub fn log(self: *Node, level: msg.LogLevel, message: []const u8) !void {
        if (@intFromEnum(level) < @intFromEnum(self.options.log_level)) return;
        const publisher = if (self.rosout) |*value| value else return;
        const stamp = self.timeNow();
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
