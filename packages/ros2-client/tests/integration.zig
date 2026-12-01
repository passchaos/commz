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
    });
    defer writer_context.deinit();
    var reader_context = try ros2.Context.init(gpa, .{
        .domain_id = 227,
        .name = "pubsub_reader",
    });
    defer reader_context.deinit();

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
    });
    defer server_context.deinit();
    var client_context = try ros2.Context.init(gpa, .{
        .domain_id = 229,
        .name = "service_client",
    });
    defer client_context.deinit();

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
    });
    defer server_context.deinit();
    var client_context = try ros2.Context.init(gpa, .{
        .domain_id = 230,
        .name = "basic_client",
    });
    defer client_context.deinit();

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
