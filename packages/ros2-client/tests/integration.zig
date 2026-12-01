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
