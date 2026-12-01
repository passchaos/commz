//! ROS2 action bridge for `example_interfaces/action/Fibonacci`. Built only
//! with `-Dros=true`.
//!
//! commz does not define its own action protocol here; this adapter maps one
//! ROS action goal to the r2z action client/server API so a commz-side
//! application can drive goals, feedback and results without reimplementing
//! DDS or the ROS action wire format. The bridge keeps one outstanding goal at
//! a time, which is the bounded subset needed to validate the mapping.

const std = @import("std");
const r2z = @import("r2z");
const commz = @import("commz");

pub const max_fibonacci_order: usize = 32;
pub const GoalState = r2z.ActionGoalState;

pub const Error = r2z.RclError || r2z.RmwError || std.mem.Allocator.Error || error{
    OrderTooLarge,
    SequenceTooLarge,
    NoActiveGoal,
    GoalMismatch,
    MissingGoalStatus,
};

pub const AcceptedGoal = struct {
    goal_id: [16]u8,
    order: i32,
};

pub const Feedback = struct {
    goal_id: [16]u8,
    sequence_len: usize,
};

pub const Result = struct {
    status: r2z.ActionGoalState,
    sequence_len: usize,
};

pub const FibonacciActionBridge = struct {
    allocator: std.mem.Allocator,
    context: r2z.Context,
    node: r2z.Node,
    clock: r2z.Clock,
    client: r2z.ActionClient,
    server: r2z.ActionServer,
    active_goal_id: ?[16]u8 = null,
    active_order: i32 = 0,
    active_handle: ?r2z.ActionGoalHandle = null,

    pub fn init(
        allocator: std.mem.Allocator,
        action_name: [:0]const u8,
        node_name: [:0]const u8,
    ) Error!*FibonacciActionBridge {
        const bridge = try allocator.create(FibonacciActionBridge);
        errdefer allocator.destroy(bridge);

        bridge.context = try r2z.Context.initDefault();
        errdefer bridge.context.deinit();

        bridge.node = try r2z.Node.init(&bridge.context, node_name, "");
        errdefer bridge.node.deinit();

        bridge.clock = try r2z.Clock.steady();
        errdefer bridge.clock.deinit();

        bridge.client = try bridge.node.createActionClient(
            r2z.getFibonacciActionTypeSupport(),
            action_name,
        );
        errdefer bridge.client.deinit();

        bridge.server = try bridge.node.createActionServer(
            &bridge.clock,
            r2z.getFibonacciActionTypeSupport(),
            action_name,
        );
        errdefer bridge.server.deinit();

        bridge.allocator = allocator;
        bridge.active_goal_id = null;
        bridge.active_order = 0;
        bridge.active_handle = null;
        return bridge;
    }

    pub fn deinit(self: *FibonacciActionBridge) void {
        // `notifyGoalDone` finalizes the server-owned goal handle, so the
        // optional copy must not be deinitialized separately.
        self.finishActiveGoal() catch {};
        self.server.deinit();
        self.client.deinit();
        self.clock.deinit();
        self.node.deinit();
        self.context.deinit();
        self.allocator.destroy(self);
    }

    // -- client side -------------------------------------------------------

    /// Wait for the action server to appear. Returns false on timeout.
    pub fn waitForServer(self: *FibonacciActionBridge, timeout_ns: i64) Error!bool {
        return self.client.waitForServer(timeout_ns);
    }

    /// Send a Fibonacci goal and return its generated goal id.
    pub fn sendGoal(self: *FibonacciActionBridge, order: i32) Error![16]u8 {
        if (order <= 0 or @as(usize, @intCast(order)) > max_fibonacci_order) return error.OrderTooLarge;
        var goal_id: [16]u8 = undefined;
        std.mem.writeInt(u64, goal_id[0..8], commz.platform.randomU64(), .little);
        std.mem.writeInt(u64, goal_id[8..16], commz.platform.randomU64(), .little);

        var request = try r2z.FibonacciSendGoalRequest.init(goal_id, order);
        defer request.deinit();
        _ = try self.client.sendGoalRequest(&request);
        return goal_id;
    }

    /// Take one goal response. Returns null when none is pending.
    pub fn takeGoalResponse(self: *FibonacciActionBridge) Error!?bool {
        var response = try r2z.FibonacciSendGoalResponse.init(false);
        defer response.deinit();
        _ = (try self.client.takeGoalResponse(&response)) orelse return null;
        return response.accepted();
    }

    /// Request the result for a previously accepted goal.
    pub fn requestResult(self: *FibonacciActionBridge, goal_id: [16]u8) Error!void {
        var request = try r2z.FibonacciGetResultRequest.init(goal_id);
        defer request.deinit();
        _ = try self.client.sendResultRequest(&request);
    }

    /// Take one result response into `out`. Returns null when none is pending.
    pub fn takeResult(self: *FibonacciActionBridge, out: []i32) Error!?Result {
        var response = try r2z.FibonacciGetResultResponse.init();
        defer response.deinit();
        if ((try self.client.takeResultResponse(&response)) == null) return null;
        const status = response.status() orelse return error.MissingGoalStatus;
        const sequence = response.sequence();
        if (sequence.len > out.len) return error.SequenceTooLarge;
        @memcpy(out[0..sequence.len], sequence);
        return .{ .status = status, .sequence_len = sequence.len };
    }

    /// Take one feedback message into `out`. Returns null when none is pending.
    pub fn takeFeedback(self: *FibonacciActionBridge, out: []i32) Error!?Feedback {
        var feedback = try r2z.FibonacciFeedbackMessage.init(.{0} ** 16, &.{});
        defer feedback.deinit();
        if (!try self.client.takeFeedback(&feedback)) return null;
        const sequence = feedback.sequence();
        if (sequence.len > out.len) return error.SequenceTooLarge;
        @memcpy(out[0..sequence.len], sequence);
        return .{ .goal_id = feedback.goalId(), .sequence_len = sequence.len };
    }

    // -- server side -------------------------------------------------------

    /// Take and accept one goal request. Sends the goal response and publishes
    /// an initial feedback sample containing the whole sequence. Returns null
    /// when no request is pending.
    pub fn acceptGoalOnce(self: *FibonacciActionBridge) Error!?AcceptedGoal {
        var request = try r2z.FibonacciSendGoalRequest.init(.{0} ** 16, 0);
        defer request.deinit();
        var header = (try self.server.takeGoalRequest(&request)) orelse return null;
        const goal_id = request.goalId();
        const order = request.order();

        var info = r2z.ActionGoalInfo.init(goal_id);
        const now_ns = try self.clock.now();
        info.raw.stamp.sec = @intCast(@divFloor(now_ns, std.time.ns_per_s));
        info.raw.stamp.nanosec = @intCast(@mod(now_ns, std.time.ns_per_s));

        if (order <= 0 or @as(usize, @intCast(order)) > max_fibonacci_order) {
            var rejected = try r2z.FibonacciSendGoalResponse.init(false);
            defer rejected.deinit();
            try self.server.sendGoalResponse(&header, &rejected);
            return error.OrderTooLarge;
        }

        try self.finishActiveGoal();

        var handle = try self.server.acceptNewGoal(&info);
        errdefer handle.deinit();
        try handle.execute();

        var stamp = try r2z.TimeMsg.initFromNanoseconds(now_ns);
        var accepted = try r2z.FibonacciSendGoalResponse.initWithStamp(true, &stamp);
        defer accepted.deinit();
        try self.server.sendGoalResponse(&header, &accepted);

        try self.publishFeedback(goal_id, order);

        self.active_handle = handle;
        self.active_goal_id = goal_id;
        self.active_order = order;
        return .{ .goal_id = goal_id, .order = order };
    }

    /// Publish a feedback sample for `goal_id` containing the full sequence.
    pub fn publishFeedback(self: *FibonacciActionBridge, goal_id: [16]u8, order: i32) Error!void {
        var buffer: [max_fibonacci_order]i32 = undefined;
        const sequence = fibonacciSequence(order, &buffer);
        var feedback = try r2z.FibonacciFeedbackMessage.init(goal_id, sequence);
        defer feedback.deinit();
        try self.server.publishFeedback(&feedback);
    }

    /// Complete the active goal: transition to succeeded, notify the server,
    /// then take one result request and send the result response. Returns null
    /// when no result request is pending.
    pub fn completeGoalOnce(self: *FibonacciActionBridge) Error!bool {
        const goal_id = self.active_goal_id orelse return error.NoActiveGoal;

        var request = try r2z.FibonacciGetResultRequest.init(goal_id);
        defer request.deinit();
        var header = (try self.server.takeResultRequest(&request)) orelse return false;
        if (!std.mem.eql(u8, &request.goalId(), &goal_id)) return error.GoalMismatch;

        var buffer: [max_fibonacci_order]i32 = undefined;
        const sequence = fibonacciSequence(self.active_order, &buffer);

        if (self.active_handle) |*handle| {
            try handle.succeed();
            self.active_handle = null;
        }
        try self.server.notifyGoalDone();

        var response = try r2z.FibonacciGetResultResponse.initWith(.succeeded, sequence);
        defer response.deinit();
        try self.server.sendResultResponse(&header, &response);

        self.active_goal_id = null;
        self.active_order = 0;
        return true;
    }

    /// Abort and finalize any outstanding goal so the server can accept a new
    /// one. `notifyGoalDone` owns the finalization of the server goal handle.
    fn finishActiveGoal(self: *FibonacciActionBridge) Error!void {
        if (self.active_handle) |*handle| {
            handle.abort() catch {};
            self.active_handle = null;
            try self.server.notifyGoalDone();
            self.active_goal_id = null;
            self.active_order = 0;
        }
    }
};

/// Standard Fibonacci sequence: 0, 1, 1, 2, 3, ... truncated to `order`.
pub fn fibonacciSequence(order: i32, out: *[max_fibonacci_order]i32) []const i32 {
    if (order <= 0) return out[0..0];
    const len: usize = @intCast(@min(order, @as(i32, @intCast(max_fibonacci_order))));
    out[0] = 0;
    if (len > 1) out[1] = 1;
    var index: usize = 2;
    while (index < len) : (index += 1) {
        out[index] = out[index - 1] + out[index - 2];
    }
    return out[0..len];
}

test "action bridge: fibonacci sequence" {
    var buffer: [max_fibonacci_order]i32 = undefined;
    const sequence = fibonacciSequence(8, &buffer);
    try std.testing.expectEqualSlices(i32, &.{ 0, 1, 1, 2, 3, 5, 8, 13 }, sequence);
}
