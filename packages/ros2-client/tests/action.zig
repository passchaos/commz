//! ROS 2 action lifecycle and status backpressure integration.
const std = @import("std");
const ros2 = @import("ros2_client");
const ddsz = ros2.ddsz;
const waitForDiscovery = @import("helpers.zig").waitForDiscovery;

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
    failure: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),

    fn run(self: *FibonacciRunner) void {
        while (!self.stop.load(.acquire)) {
            self.serveOnce() catch |err| {
                self.failure.store(@intFromError(err), .release);
                return;
            };
            self.node.spinOnce(5) catch |err| {
                self.failure.store(@intFromError(err), .release);
                return;
            };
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

    const action_name = try std.fmt.allocPrint(gpa, "/fibonacci_{d}", .{std.os.linux.getpid()});
    defer gpa.free(action_name);
    var server = try FibonacciActionServer.init(&server_node, action_name, .{});
    defer server.deinit();
    var client = try FibonacciActionClient.init(&client_node, action_name, .{ .mapping = .enhanced });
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
    const goal2 = client.sendGoal(.{ .order = 20 }, 10000) catch |err| {
        const failure = runner.failure.load(.acquire);
        if (failure != 0) std.debug.print("action runner stopped: {s}\n", .{@errorName(@errorFromInt(failure))});
        return err;
    };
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

test "action client continues after delayed status acknowledgments" {
    const gpa = std.testing.allocator;
    var server_context = try ros2.Context.init(gpa, .{ .domain_id = 195, .name = "status_server", .start_reactor = false });
    defer server_context.deinit();
    var client_context = try ros2.Context.init(gpa, .{ .domain_id = 195, .name = "status_client", .start_reactor = false });
    defer client_context.deinit();
    try waitForDiscovery(&server_context, &client_context, 10000);
    var server_node = try server_context.newNode(try ros2.NodeName.init("/", "status_server"), .{ .enable_rosout = false, .start_parameter_services = false, .enable_clock = false });
    defer server_node.deinit();
    var client_node = try client_context.newNode(try ros2.NodeName.init("/", "status_client"), .{ .enable_rosout = false, .start_parameter_services = false, .enable_clock = false });
    defer client_node.deinit();
    var status_qos = ros2.qos.action_status;
    status_qos.reliability.max_blocking_ns = 500 * std.time.ns_per_ms;
    const action_name = try std.fmt.allocPrint(gpa, "/status_backpressure_{d}", .{std.os.linux.getpid()});
    defer gpa.free(action_name);
    var server = try FibonacciActionServer.init(&server_node, action_name, .{ .status_qos = status_qos });
    defer server.deinit();
    var client = try FibonacciActionClient.init(&client_node, action_name, .{ .mapping = .enhanced });
    defer client.deinit();
    const status_writer = server.status_pub.writer.local;
    const match_deadline = ddsz.rtps.types.monotonicNanos() + 3 * std.time.ns_per_s;
    var next_announcement: i64 = 0;
    while (ddsz.rtps.types.monotonicNanos() < match_deadline) {
        const now = ddsz.rtps.types.monotonicNanos();
        if (now >= next_announcement) {
            server_context.participant.reannounceWriter(status_writer);
            client_context.participant.reannounceReader(client.status.reader.local);
            next_announcement = now + 100 * std.time.ns_per_ms;
        }
        try server_context.step(1);
        try client_context.step(1);
        if (status_writer.matchedCount() > 0 and client.status.reader.matchedCount() > 0) break;
    }
    try std.testing.expect(status_writer.matchedCount() > 0);
    try std.testing.expect(client.status.reader.matchedCount() > 0);
    var blackhole = try ddsz.transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer blackhole.close();
    var storage: std.os.linux.sockaddr.storage = undefined;
    var address_len: std.os.linux.socklen_t = @sizeOf(@TypeOf(storage));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(blackhole.fd, @ptrCast(&storage), &address_len)));
    const drop_address = ddsz.transport.fromSockaddr(&storage);
    const endpoint = client_context.participant.remote_endpoints.getPtr(status_writer.guid) orelse return error.NoStatusMatch;
    const actual_locator = endpoint.unicast;
    endpoint.unicast = ddsz.rtps.types.Locator.udpV4(drop_address.ip, drop_address.port);
    var stop = std.atomic.Value(bool).init(false);
    var runner = FibonacciRunner{ .server = &server, .node = &server_node, .stop = &stop };
    {
        const thread = try std.Thread.spawn(.{}, FibonacciRunner.run, .{&runner});
        defer {
            stop.store(true, .release);
            thread.join();
        }
        const first = try client.sendGoal(.{ .order = 5 }, 10000);
        try std.testing.expect(first.accepted);
        const result = try client.requestResult(first.goal_id, 10000);
        defer ddsz.cdr.freeDecoded(@TypeOf(result), &result, gpa);
        var packet: [512]u8 = undefined;
        // The result reply can arrive before the deferred status ACK is due.
        // Keep the client progressing while observing the injected ACK route.
        const capture_deadline = ddsz.rtps.types.monotonicNanos() + 100 * std.time.ns_per_ms;
        var captured = false;
        while (!captured and ddsz.rtps.types.monotonicNanos() < capture_deadline) {
            try client_context.step(1);
            captured = (try blackhole.recvFrom(&packet, null)) != null;
        }
        try std.testing.expect(captured);
        // The server has sent the result but cannot replace KEEP_LAST(1)
        // status until the first status ACK returns. No reactor can help it.
        const blocked_deadline = ddsz.rtps.types.monotonicNanos() + 50 * std.time.ns_per_ms;
        while (status_writer.wait_incoming.load(.acquire) == 0 and ddsz.rtps.types.monotonicNanos() < blocked_deadline) std.atomic.spinLoopHint();
        try std.testing.expect(status_writer.wait_incoming.load(.acquire) != 0);
        const current = client_context.participant.remote_endpoints.getPtr(status_writer.guid) orelse return error.NoStatusMatch;
        current.unicast = actual_locator;
        const second = try client.sendGoal(.{ .order = 20 }, 10000);
        try std.testing.expect(second.accepted);
        const cancel = try client.cancelGoal(second.goal_id, 10000);
        defer ddsz.cdr.freeDecoded(@TypeOf(cancel), &cancel, gpa);
        try std.testing.expectEqual(ros2.action.CancelReturnCode.none, cancel.return_code);
        const result2 = try client.requestResult(second.goal_id, 10000);
        defer ddsz.cdr.freeDecoded(@TypeOf(result2), &result2, gpa);
        try std.testing.expectEqual(ros2.action.GoalStatusEnum.canceled, result2.status);
    }
    try std.testing.expectEqual(@as(u16, 0), runner.failure.load(.acquire));
}
