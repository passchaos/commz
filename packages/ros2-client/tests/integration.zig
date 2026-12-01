//! Integration tests for ros2-client: two contexts in one process exchange
//! pub/sub samples and service requests over ddsz UDP loopback discovery.
const std = @import("std");
const ros2 = @import("ros2_client");
const ddsz = ros2.ddsz;

const AddTwoIntsRequest = struct {
    a: i64 = 0,
    b: i64 = 0,
};
const AddTwoIntsResponse = struct {
    sum: i64 = 0,
};

const add_two_ints = ros2.ServiceTypeName{
    .package = "example_interfaces",
    .name = "AddTwoInts",
};

/// Wait until both participants have discovered each other. Creating an
/// endpoint before the peer knows the participant can lose its SEDP
/// announcement, so tests establish discovery first.
fn waitForDiscovery(a: *ros2.Context, b: *ros2.Context, timeout_ms: u64) !void {
    const deadline = ddsz.rtps.types.monotonicNanos() +
        @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        if (a.participant.participantCount() > 0 and b.participant.participantCount() > 0) return;
        try a.step(5);
        try b.step(5);
    }
    return error.DiscoveryTimeout;
}

fn addTwoIntsHandler(_: ?*anyopaque, request: *const AddTwoIntsRequest) AddTwoIntsResponse {
    return .{ .sum = request.a + request.b };
}

fn serveRequests(server: *ros2.service.Server(AddTwoIntsRequest, AddTwoIntsResponse), count: usize) void {
    var served: usize = 0;
    while (served < count) {
        const handled = server.serve(10000, null, addTwoIntsHandler) catch false;
        if (!handled) return;
        served += 1;
    }
}

test "publisher and subscription exchange typed samples with metadata" {
    const gpa = std.testing.allocator;
    var writer_context = try ros2.Context.init(gpa, .{
        .domain_id = 227,
        .name = "pubsub_writer",
        .start_reactor = false,
    });
    defer writer_context.deinit();
    var reader_context = try ros2.Context.init(gpa, .{
        .domain_id = 227,
        .name = "pubsub_reader",
        .start_reactor = false,
    });
    defer reader_context.deinit();
    try waitForDiscovery(&writer_context, &reader_context, 10000);

    var writer_node = try writer_context.newNode(try ros2.NodeName.init("/", "talker"), .{
        .enable_rosout = false,
    });
    defer writer_node.deinit();
    var reader_node = try reader_context.newNode(try ros2.NodeName.init("/", "listener"), .{
        .enable_rosout = false,
    });
    defer reader_node.deinit();

    var publisher = try writer_node.createPublisher(
        ros2.msg.std_msgs.msg.String,
        ros2.msg.std_msgs.msg.StringTypeName,
        "/chatter",
        ros2.qos.publisher_default.withDepth(10),
    );
    defer publisher.deinit();
    var subscription = try reader_node.createSubscription(
        ros2.msg.std_msgs.msg.String,
        ros2.msg.std_msgs.msg.StringTypeName,
        "/chatter",
        ros2.qos.subscription_default.withDepth(10),
    );
    defer subscription.deinit();

    // Wait for discovery and endpoint matching before publishing.
    const match_deadline = ddsz.rtps.types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (ddsz.rtps.types.monotonicNanos() < match_deadline) {
        if (publisher.matchedSubscriptions() > 0 and subscription.matchedPublishers() > 0) break;
        try writer_context.step(5);
        try reader_context.step(5);
    }
    try std.testing.expect(publisher.matchedSubscriptions() > 0);

    try publisher.publish(.{ .data = .{ .value = "hello" } });

    var received: ?ros2.pubsub.Sample(ros2.msg.std_msgs.msg.String) = null;
    const receive_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (ddsz.rtps.types.monotonicNanos() < receive_deadline and received == null) {
        try writer_context.step(5);
        try reader_context.step(5);
        received = try subscription.takeAllocWithInfo(gpa);
    }
    try std.testing.expect(received != null);
    var sample = received.?;
    defer sample.deinit(gpa);
    try std.testing.expectEqualStrings("hello", sample.value.data.value);
    try std.testing.expect(sample.info.sequence_number > 0);
    var nonzero = false;
    for (sample.info.publisher_gid.bytes) |byte| {
        if (byte != 0) nonzero = true;
    }
    try std.testing.expect(nonzero);
}

test "context graph lists local nodes and topics" {
    const gpa = std.testing.allocator;
    var context = try ros2.Context.init(gpa, .{
        .domain_id = 228,
        .name = "graph_test",
        .start_reactor = false,
    });
    defer context.deinit();

    var node = try context.newNode(try ros2.NodeName.init("/robot", "sensors"), .{
        .enable_rosout = false,
    });
    defer node.deinit();

    var publisher = try node.createPublisher(
        ros2.msg.std_msgs.msg.String,
        ros2.msg.std_msgs.msg.StringTypeName,
        "imu",
        ros2.qos.publisher_default,
    );
    defer publisher.deinit();

    const node_names = try context.nodeNames(gpa);
    defer ros2.Context.freeNodeNames(gpa, node_names);
    try std.testing.expectEqual(@as(usize, 1), node_names.len);
    try std.testing.expectEqualStrings("/robot/sensors", node_names[0]);

    const topics = try context.topics(gpa);
    defer ros2.Context.freeTopics(gpa, topics);
    var found = false;
    for (topics) |topic| {
        if (!std.mem.eql(u8, topic.name, "/robot/imu")) continue;
        found = true;
        try std.testing.expectEqualStrings("std_msgs::msg::dds_::String_", topic.type_name);
        try std.testing.expectEqual(@as(usize, 1), topic.publisher_count);
        try std.testing.expectEqual(@as(usize, 0), topic.subscription_count);
    }
    try std.testing.expect(found);
    try std.testing.expectEqual(@as(usize, 1), node.publisherCount("imu"));
    try std.testing.expectEqual(@as(usize, 0), node.subscriptionCount("imu"));
}

test "service server answers enhanced and CycloneDDS clients" {
    const gpa = std.testing.allocator;
    var server_context = try ros2.Context.init(gpa, .{
        .domain_id = 229,
        .name = "service_server",
        .start_reactor = false,
    });
    defer server_context.deinit();
    var client_context = try ros2.Context.init(gpa, .{
        .domain_id = 229,
        .name = "service_client",
        .start_reactor = false,
    });
    defer client_context.deinit();
    try waitForDiscovery(&server_context, &client_context, 10000);

    var server_node = try server_context.newNode(try ros2.NodeName.init("/", "server"), .{
        .enable_rosout = false,
    });
    defer server_node.deinit();
    var client_node = try client_context.newNode(try ros2.NodeName.init("/", "client"), .{
        .enable_rosout = false,
    });
    defer client_node.deinit();

    var server = try server_node.createServer(
        AddTwoIntsRequest,
        AddTwoIntsResponse,
        "/add_two_ints",
        add_two_ints,
        .{}, // auto-detect the client mapping
    );
    defer server.deinit();

    const server_thread = try std.Thread.spawn(.{}, serveRequests, .{ &server, 2 });
    defer server_thread.join();

    {
        var client = try client_node.createClient(
            AddTwoIntsRequest,
            AddTwoIntsResponse,
            "/add_two_ints",
            add_two_ints,
            .{ .mapping = .enhanced },
        );
        defer client.deinit();
        const response = try client.call(.{ .a = 2, .b = 3 }, 10000);
        try std.testing.expectEqual(@as(i64, 5), response.sum);
    }

    {
        var client = try client_node.createClient(
            AddTwoIntsRequest,
            AddTwoIntsResponse,
            "/add_two_ints",
            add_two_ints,
            .{ .mapping = .cyclone },
        );
        defer client.deinit();
        const response = try client.call(.{ .a = 10, .b = 7 }, 10000);
        try std.testing.expectEqual(@as(i64, 17), response.sum);
    }
}

test "basic service mapping correlates replies" {
    const gpa = std.testing.allocator;
    var server_context = try ros2.Context.init(gpa, .{
        .domain_id = 230,
        .name = "basic_server",
        .start_reactor = false,
    });
    defer server_context.deinit();
    var client_context = try ros2.Context.init(gpa, .{
        .domain_id = 230,
        .name = "basic_client",
        .start_reactor = false,
    });
    defer client_context.deinit();
    try waitForDiscovery(&server_context, &client_context, 10000);

    var server_node = try server_context.newNode(try ros2.NodeName.init("/", "server"), .{
        .enable_rosout = false,
    });
    defer server_node.deinit();
    var client_node = try client_context.newNode(try ros2.NodeName.init("/", "client"), .{
        .enable_rosout = false,
    });
    defer client_node.deinit();

    var server = try server_node.createServer(
        AddTwoIntsRequest,
        AddTwoIntsResponse,
        "/add_two_ints",
        add_two_ints,
        .{ .mapping = .basic },
    );
    defer server.deinit();

    const server_thread = try std.Thread.spawn(.{}, serveRequests, .{ &server, 1 });
    defer server_thread.join();

    var client = try client_node.createClient(
        AddTwoIntsRequest,
        AddTwoIntsResponse,
        "/add_two_ints",
        add_two_ints,
        .{ .mapping = .basic },
    );
    defer client.deinit();
    const response = try client.call(.{ .a = -4, .b = 9 }, 10000);
    try std.testing.expectEqual(@as(i64, 5), response.sum);
}

const rcl = ros2.msg.rcl_interfaces;
const get_parameters_type = ros2.ServiceTypeName{ .package = "rcl_interfaces", .name = "GetParameters" };
const get_parameter_types_type = ros2.ServiceTypeName{ .package = "rcl_interfaces", .name = "GetParameterTypes" };
const set_parameters_type = ros2.ServiceTypeName{ .package = "rcl_interfaces", .name = "SetParameters" };
const list_parameters_type = ros2.ServiceTypeName{ .package = "rcl_interfaces", .name = "ListParameters" };
const describe_parameters_type = ros2.ServiceTypeName{ .package = "rcl_interfaces", .name = "DescribeParameters" };

const NodeSpinner = struct {
    node: *ros2.Node,
    stop: *std.atomic.Value(bool),

    fn run(self: NodeSpinner) void {
        while (!self.stop.load(.acquire)) {
            self.node.spinOnce(10) catch return;
        }
    }
};

test "parameter services answer get, set, list, types and describe" {
    const gpa = std.testing.allocator;
    var server_context = try ros2.Context.init(gpa, .{
        .domain_id = 226,
        .name = "parameter_server",
        .start_reactor = false,
    });
    defer server_context.deinit();
    var client_context = try ros2.Context.init(gpa, .{
        .domain_id = 226,
        .name = "parameter_client",
        .start_reactor = false,
    });
    defer client_context.deinit();
    try waitForDiscovery(&server_context, &client_context, 10000);

    var server_node = try server_context.newNode(try ros2.NodeName.init("/", "params"), .{
        .enable_rosout = false,
    });
    defer server_node.deinit();
    try server_node.declareParameter("gain", .{ .double = 1.5 });
    try server_node.declareParameter("label", .{ .string = "zig" });

    var client_node = try client_context.newNode(try ros2.NodeName.init("/", "client"), .{
        .enable_rosout = false,
        .start_parameter_services = false,
    });
    defer client_node.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const spinner_thread = try std.Thread.spawn(.{}, NodeSpinner.run, .{NodeSpinner{
        .node = &server_node,
        .stop = &stop,
    }});
    defer {
        stop.store(true, .release);
        spinner_thread.join();
    }

    {
        const Request = rcl.srv.GetParameters.Request;
        const Response = rcl.srv.GetParameters.Response;
        var client = try client_node.createClient(Request, Response, "/params/get_parameters", get_parameters_type, .{ .mapping = .enhanced });
        defer client.deinit();
        const response = try client.call(.{ .names = &.{ .{ .value = "gain" }, .{ .value = "missing" } } }, 10000);
        defer ddsz.cdr.freeDecoded(Response, &response, gpa);
        try std.testing.expectEqual(@as(usize, 2), response.values.len);
        try std.testing.expectEqual(rcl.msg.ParameterType.double, response.values[0].type);
        try std.testing.expectEqual(@as(f64, 1.5), response.values[0].double_value);
        try std.testing.expectEqual(rcl.msg.ParameterType.not_set, response.values[1].type);
    }

    {
        const Request = rcl.srv.GetParameterTypes.Request;
        const Response = rcl.srv.GetParameterTypes.Response;
        var client = try client_node.createClient(Request, Response, "/params/get_parameter_types", get_parameter_types_type, .{ .mapping = .enhanced });
        defer client.deinit();
        const response = try client.call(.{ .names = &.{.{ .value = "label" }} }, 10000);
        defer ddsz.cdr.freeDecoded(Response, &response, gpa);
        try std.testing.expectEqual(@as(usize, 1), response.types.len);
        try std.testing.expectEqual(rcl.msg.ParameterType.string, response.types[0]);
    }

    {
        const Request = rcl.srv.SetParameters.Request;
        const Response = rcl.srv.SetParameters.Response;
        var client = try client_node.createClient(Request, Response, "/params/set_parameters", set_parameters_type, .{ .mapping = .enhanced });
        defer client.deinit();
        const response = try client.call(.{
            .parameters = &.{.{
                .name = .{ .value = "gain" },
                .value = .{ .type = rcl.msg.ParameterType.double, .double_value = 2.5 },
            }},
        }, 10000);
        defer ddsz.cdr.freeDecoded(Response, &response, gpa);
        try std.testing.expectEqual(@as(usize, 1), response.results.len);
        try std.testing.expect(response.results[0].successful);
        try std.testing.expectEqual(@as(f64, 2.5), server_node.getParameter("gain").?.double);
    }

    {
        const Request = rcl.srv.ListParameters.Request;
        const Response = rcl.srv.ListParameters.Response;
        var client = try client_node.createClient(Request, Response, "/params/list_parameters", list_parameters_type, .{ .mapping = .enhanced });
        defer client.deinit();
        const response = try client.call(.{ .prefixes = &.{}, .depth = 0 }, 10000);
        defer ddsz.cdr.freeDecoded(Response, &response, gpa);
        var found_gain = false;
        var found_use_sim_time = false;
        for (response.result.names) |name| {
            if (std.mem.eql(u8, name.value, "gain")) found_gain = true;
            if (std.mem.eql(u8, name.value, "use_sim_time")) found_use_sim_time = true;
        }
        try std.testing.expect(found_gain);
        try std.testing.expect(found_use_sim_time);
    }

    {
        const Request = rcl.srv.DescribeParameters.Request;
        const Response = rcl.srv.DescribeParameters.Response;
        var client = try client_node.createClient(Request, Response, "/params/describe_parameters", describe_parameters_type, .{ .mapping = .enhanced });
        defer client.deinit();
        const response = try client.call(.{ .names = &.{ .{ .value = "label" }, .{ .value = "unknown" } } }, 10000);
        defer ddsz.cdr.freeDecoded(Response, &response, gpa);
        try std.testing.expectEqual(@as(usize, 2), response.descriptors.len);
        try std.testing.expectEqual(rcl.msg.ParameterType.string, response.descriptors[0].type);
        try std.testing.expectEqual(rcl.msg.ParameterType.not_set, response.descriptors[1].type);
    }
}

const FibonacciGoal = struct {
    order: i32 = 0,
};
const FibonacciResult = struct {
    sequence: []const i32 = &.{},
};
const FibonacciFeedback = struct {
    sequence: []const i32 = &.{},
};
const fibonacci_action = ros2.ActionTypeName{
    .package = "example_interfaces",
    .name = "Fibonacci",
};
const FibonacciActionServer = ros2.action.Server(FibonacciGoal, FibonacciResult, FibonacciFeedback, fibonacci_action);
const FibonacciActionClient = ros2.action.Client(FibonacciGoal, FibonacciResult, FibonacciFeedback, fibonacci_action);

fn fibonacci(order: i32, buffer: []i32) []const i32 {
    const n: usize = if (order <= 0) 0 else @min(@as(usize, @intCast(order)), buffer.len);
    if (n == 0) return buffer[0..0];
    buffer[0] = 0;
    if (n > 1) buffer[1] = 1;
    var i: usize = 2;
    while (i < n) : (i += 1) buffer[i] = buffer[i - 1] + buffer[i - 2];
    return buffer[0..n];
}

const FibonacciRunner = struct {
    server: *FibonacciActionServer,
    node: *ros2.Node,
    stop: *std.atomic.Value(bool),
    current: ?ros2.GoalId = null,
    sequence: [64]i32 = undefined,
    sequence_len: usize = 0,
    canceled: bool = false,
    last_feedback_ns: i64 = 0,

    fn run(self: *FibonacciRunner) void {
        while (!self.stop.load(.acquire)) {
            self.serveOnce() catch return;
            self.node.spinOnce(5) catch return;
        }
    }

    fn serveOnce(self: *FibonacciRunner) !void {
        if (try self.server.receiveGoal()) |goal| {
            var new_goal = goal;
            defer new_goal.deinit(self.node.context.allocator);
            if (self.current) |current| {
                // Duplicate goal id: repeat the acceptance without restarting.
                try self.server.sendGoalResponse(new_goal.request_id, current.eql(new_goal.goal_id));
                return;
            }
            try self.server.sendGoalResponse(new_goal.request_id, true);
            self.current = new_goal.goal_id;
            self.canceled = false;
            self.last_feedback_ns = 0;
            const sequence = fibonacci(new_goal.goal.order, &self.sequence);
            self.sequence_len = sequence.len;
            try self.server.publishStatus(.{ .status_list = &.{.{
                .goal_info = .{ .goal_id = new_goal.goal_id },
                .status = ros2.action.GoalStatusEnum.executing,
            }} });
            try self.server.publishFeedback(new_goal.goal_id, .{ .sequence = sequence });
        }

        // Repeat feedback so a client that subscribes slightly after the goal
        // still observes progress.
        if (self.current) |goal_id| {
            if (!self.canceled) {
                const now = ddsz.rtps.types.monotonicNanos();
                if (now - self.last_feedback_ns >= 20 * std.time.ns_per_ms) {
                    self.last_feedback_ns = now;
                    try self.server.publishFeedback(goal_id, .{ .sequence = self.sequence[0..self.sequence_len] });
                }
            }
        }

        if (try self.server.receiveCancelRequest()) |cancel| {
            var goal_infos: [1]ros2.action.GoalInfo = undefined;
            var count: usize = 0;
            if (self.current) |goal_id| {
                if (cancel.goal_info.goal_id.isZero() or cancel.goal_info.goal_id.eql(goal_id)) {
                    goal_infos[0] = .{ .goal_id = goal_id };
                    count = 1;
                    self.canceled = true;
                    try self.server.publishStatus(.{ .status_list = &.{.{
                        .goal_info = .{ .goal_id = goal_id },
                        .status = ros2.action.GoalStatusEnum.canceling,
                    }} });
                }
            }
            try self.server.sendCancelResponse(cancel.request_id, .{
                .return_code = if (count > 0) ros2.action.CancelReturnCode.none else ros2.action.CancelReturnCode.rejected,
                .goals_canceling = goal_infos[0..count],
            });
        }

        if (try self.server.receiveResultRequest()) |request| {
            if (self.current) |goal_id| {
                if (request.goal_id.eql(goal_id)) {
                    const status: i8 = if (self.canceled)
                        ros2.action.GoalStatusEnum.canceled
                    else
                        ros2.action.GoalStatusEnum.succeeded;
                    try self.server.sendResult(request.request_id, status, .{
                        .sequence = self.sequence[0..self.sequence_len],
                    });
                    try self.server.publishStatus(.{ .status_list = &.{.{
                        .goal_info = .{ .goal_id = goal_id },
                        .status = status,
                    }} });
                    self.current = null;
                }
            }
        }
    }
};

test "action client and server exchange goal, feedback, result and cancel" {
    const gpa = std.testing.allocator;
    var server_context = try ros2.Context.init(gpa, .{
        .domain_id = 196,
        .name = "action_server",
        .start_reactor = false,
    });
    defer server_context.deinit();
    var client_context = try ros2.Context.init(gpa, .{
        .domain_id = 196,
        .name = "action_client",
        .start_reactor = false,
    });
    defer client_context.deinit();
    try waitForDiscovery(&server_context, &client_context, 10000);

    var server_node = try server_context.newNode(try ros2.NodeName.init("/", "fibonacci_server"), .{
        .enable_rosout = false,
        .start_parameter_services = false,
    });
    defer server_node.deinit();
    var client_node = try client_context.newNode(try ros2.NodeName.init("/", "fibonacci_client"), .{
        .enable_rosout = false,
        .start_parameter_services = false,
    });
    defer client_node.deinit();

    var server = try FibonacciActionServer.init(&server_node, "/fibonacci", .{});
    defer server.deinit();
    var client = try FibonacciActionClient.init(&client_node, "/fibonacci", .{ .mapping = .enhanced });
    defer client.deinit();

    var stop = std.atomic.Value(bool).init(false);
    var runner = FibonacciRunner{
        .server = &server,
        .node = &server_node,
        .stop = &stop,
    };
    const server_thread = try std.Thread.spawn(.{}, FibonacciRunner.run, .{&runner});
    defer {
        stop.store(true, .release);
        server_thread.join();
    }

    // Goal, result and feedback.
    const goal = try client.sendGoal(.{ .order = 5 }, 10000);
    try std.testing.expect(goal.accepted);
    const result = try client.requestResult(goal.goal_id, 10000);
    defer ddsz.cdr.freeDecoded(@TypeOf(result), &result, gpa);
    try std.testing.expectEqual(ros2.action.GoalStatusEnum.succeeded, result.status);
    try std.testing.expectEqualSlices(i32, &.{ 0, 1, 1, 2, 3 }, result.result.sequence);

    var feedback: ?FibonacciFeedback = null;
    const feedback_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (feedback == null and ddsz.rtps.types.monotonicNanos() < feedback_deadline) {
        feedback = try client.takeFeedback(goal.goal_id);
        try client_node.spinOnce(5);
    }
    try std.testing.expect(feedback != null);
    var feedback_value = feedback.?;
    defer ddsz.cdr.freeDecoded(FibonacciFeedback, &feedback_value, gpa);
    try std.testing.expectEqualSlices(i32, &.{ 0, 1, 1, 2, 3 }, feedback_value.sequence);

    // Cancel the next goal before it produces a result.
    const goal2 = try client.sendGoal(.{ .order = 20 }, 10000);
    try std.testing.expect(goal2.accepted);
    const cancel = try client.cancelGoal(goal2.goal_id, 10000);
    defer ddsz.cdr.freeDecoded(@TypeOf(cancel), &cancel, gpa);
    try std.testing.expectEqual(ros2.action.CancelReturnCode.none, cancel.return_code);
    try std.testing.expectEqual(@as(usize, 1), cancel.goals_canceling.len);
    try std.testing.expect(cancel.goals_canceling[0].goal_id.eql(goal2.goal_id));

    const result2 = try client.requestResult(goal2.goal_id, 10000);
    defer ddsz.cdr.freeDecoded(@TypeOf(result2), &result2, gpa);
    try std.testing.expectEqual(ros2.action.GoalStatusEnum.canceled, result2.status);
}

test "/clock updates simulation time when use_sim_time is set" {
    const gpa = std.testing.allocator;
    var publisher_context = try ros2.Context.init(gpa, .{
        .domain_id = 190,
        .name = "clock_publisher",
        .start_reactor = false,
    });
    defer publisher_context.deinit();
    var listener_context = try ros2.Context.init(gpa, .{
        .domain_id = 190,
        .name = "clock_listener",
        .start_reactor = false,
    });
    defer listener_context.deinit();
    try waitForDiscovery(&publisher_context, &listener_context, 10000);

    var publisher_node = try publisher_context.newNode(try ros2.NodeName.init("/", "clock_pub"), .{
        .enable_rosout = false,
        .start_parameter_services = false,
        .enable_clock = false,
    });
    defer publisher_node.deinit();
    var listener_node = try listener_context.newNode(try ros2.NodeName.init("/", "clock_sub"), .{
        .enable_rosout = false,
        .start_parameter_services = false,
    });
    defer listener_node.deinit();

    try listener_node.setParameter("use_sim_time", .{ .boolean = true });
    var publisher = try publisher_node.createPublisher(
        ros2.msg.rosgraph_msgs.msg.Clock,
        ros2.msg.rosgraph_msgs.msg.ClockTypeName,
        "/clock",
        ros2.qos.publisher_default,
    );
    defer publisher.deinit();

    const deadline = ddsz.rtps.types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (ddsz.rtps.types.monotonicNanos() < deadline and publisher.matchedSubscriptions() == 0) {
        try publisher_context.step(5);
        try listener_context.step(5);
    }
    try std.testing.expect(publisher.matchedSubscriptions() > 0);

    try publisher.publish(.{ .clock = .{ .sec = 1234, .nanosec = 5678 } });
    while (ddsz.rtps.types.monotonicNanos() < deadline and listener_node.simTime().sec != 1234) {
        try listener_context.step(5);
        _ = try listener_node.pollClock();
    }
    const simulated = listener_node.simTime();
    try std.testing.expectEqual(@as(i32, 1234), simulated.sec);
    try std.testing.expectEqual(@as(u32, 5678), simulated.nanosec);
    const now = listener_node.timeNow();
    try std.testing.expectEqual(@as(i32, 1234), now.sec);
    try std.testing.expectEqual(@as(u32, 5678), now.nanosec);
    try std.testing.expect(listener_node.timeNowNotSimulated().sec > 1_600_000_000);
}

test "ros_discovery_info shares node names between contexts" {
    const gpa = std.testing.allocator;
    var context_a = try ros2.Context.init(gpa, .{
        .domain_id = 186,
        .name = "discovery_a",
        .start_reactor = false,
    });
    defer context_a.deinit();
    var context_b = try ros2.Context.init(gpa, .{
        .domain_id = 186,
        .name = "discovery_b",
        .start_reactor = false,
    });
    defer context_b.deinit();

    var node_a = try context_a.newNode(try ros2.NodeName.init("/", "alpha"), .{
        .enable_rosout = false,
        .start_parameter_services = false,
        .enable_clock = false,
    });
    defer node_a.deinit();
    var node_b = try context_b.newNode(try ros2.NodeName.init("/robot", "beta"), .{
        .enable_rosout = false,
        .start_parameter_services = false,
        .enable_clock = false,
    });
    defer node_b.deinit();

    const deadline = ddsz.rtps.types.monotonicNanos() + 10 * std.time.ns_per_s;
    var seen_both = false;
    while (ddsz.rtps.types.monotonicNanos() < deadline and !seen_both) {
        try context_a.step(5);
        try context_b.step(5);
        const names = try context_a.nodeNames(gpa);
        defer ros2.Context.freeNodeNames(gpa, names);
        var has_alpha = false;
        var has_beta = false;
        for (names) |name| {
            if (std.mem.eql(u8, name, "/alpha")) has_alpha = true;
            if (std.mem.eql(u8, name, "/robot/beta")) has_beta = true;
        }
        seen_both = has_alpha and has_beta;
    }
    try std.testing.expect(seen_both);
}

test "declared parameters and /rosout reading" {
    const gpa = std.testing.allocator;
    var logger_context = try ros2.Context.init(gpa, .{
        .domain_id = 184,
        .name = "rosout_logger",
        .start_reactor = false,
    });
    defer logger_context.deinit();
    var talker_context = try ros2.Context.init(gpa, .{
        .domain_id = 184,
        .name = "rosout_talker",
        .start_reactor = false,
    });
    defer talker_context.deinit();
    try waitForDiscovery(&logger_context, &talker_context, 10000);

    var logger_node = try logger_context.newNode(try ros2.NodeName.init("/", "logger"), .{
        .enable_rosout = false,
        .enable_rosout_reading = true,
        .start_parameter_services = false,
        .enable_clock = false,
    });
    defer logger_node.deinit();
    var talker_node = try talker_context.newNode(try ros2.NodeName.init("/", "talker"), .{
        .start_parameter_services = false,
        .enable_clock = false,
        .declared_parameters = &.{
            .{ .name = "gain", .value = .{ .double = 2.5 } },
            .{ .name = "label", .value = .{ .string = "zig" } },
        },
    });
    defer talker_node.deinit();

    try std.testing.expect(talker_node.hasParameter("gain"));
    try std.testing.expectEqual(@as(f64, 2.5), talker_node.getParameter("gain").?.double);
    try std.testing.expectEqualStrings("zig", talker_node.getParameter("label").?.string);

    const match_deadline = ddsz.rtps.types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (ddsz.rtps.types.monotonicNanos() < match_deadline) {
        try logger_context.step(5);
        try talker_context.step(5);
        if (logger_node.rosout_subscription.?.matchedPublishers() > 0) break;
    }
    try std.testing.expect(logger_node.rosout_subscription.?.matchedPublishers() > 0);

    try talker_node.log(.info, "hello from talker");
    var received: ?ros2.msg.rcl_interfaces.msg.Log = null;
    const receive_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (received == null and ddsz.rtps.types.monotonicNanos() < receive_deadline) {
        try logger_context.step(5);
        try talker_context.step(5);
        received = try logger_node.takeLog();
    }
    try std.testing.expect(received != null);
    var log = received.?;
    defer ddsz.cdr.freeDecoded(@TypeOf(log), &log, gpa);
    try std.testing.expectEqualStrings("hello from talker", log.msg.value);
    try std.testing.expectEqualStrings("/talker", log.name.value);
    try std.testing.expectEqual(@as(u8, 20), log.level);
}
