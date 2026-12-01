//! ROS 2 actions over ddsz.
//!
//! An action named `/fibonacci` uses three services under `/_action` and two
//! topics:
//!
//! * `rq/fibonacci/_action/send_goalRequest` (SendGoal)
//! * `rq/fibonacci/_action/cancel_goalRequest` (action_msgs/CancelGoal)
//! * `rq/fibonacci/_action/get_resultRequest` (GetResult)
//! * `rt/fibonacci/_action/feedback` (pkg::action::dds_::Name_FeedbackMessage_)
//! * `rt/fibonacci/_action/status` (action_msgs::msg::dds_::GoalStatusArray_)
//!
//! `Client` and `Server` expose the low-level operations so applications can
//! run their own goal state machine, mirroring the Rust `ros2-client`.
const std = @import("std");
const ddsz = @import("ddsz");
const msg = @import("msg.zig");
const names = @import("names.zig");
const node_mod = @import("node.zig");
const pubsub = @import("pubsub.zig");
const qos = @import("qos.zig");
const service = @import("service.zig");
const time = @import("time.zig");

pub const GoalId = msg.unique_identifier_msgs.msg.UUID;
pub const GoalInfo = msg.action_msgs.msg.GoalInfo;
pub const GoalStatus = msg.action_msgs.msg.GoalStatus;
pub const GoalStatusArray = msg.action_msgs.msg.GoalStatusArray;
pub const GoalStatusEnum = msg.action_msgs.msg.GoalStatusEnum;
pub const CancelGoalRequest = msg.action_msgs.srv.CancelGoal.Request;
pub const CancelGoalResponse = msg.action_msgs.srv.CancelGoal.Response;
pub const CancelReturnCode = msg.action_msgs.srv.CancelGoal.ReturnCode;
pub const ActionTypeName = names.ActionTypeName;
pub const RequestId = service.RequestId;

pub const SendGoalResult = struct {
    goal_id: GoalId,
    accepted: bool,
    stamp: msg.builtin_interfaces.msg.Time,
};

/// Generated action service request: `pkg/action/Name_SendGoal_Request`.
pub fn SendGoalRequest(comptime G: type) type {
    return struct {
        goal_id: GoalId = .{},
        goal: G,
    };
}

/// Generated action service response: `pkg/action/Name_SendGoal_Response`.
pub const SendGoalResponse = struct {
    accepted: bool = false,
    stamp: msg.builtin_interfaces.msg.Time = .{},
};

/// Generated action service request: `pkg/action/Name_GetResult_Request`.
pub const GetResultRequest = struct {
    goal_id: GoalId = .{},
};

/// Generated action service response: `pkg/action/Name_GetResult_Response`.
pub fn GetResultResponse(comptime R: type) type {
    return struct {
        status: i8 = GoalStatusEnum.unknown,
        result: R,
    };
}

/// Generated action feedback topic message.
pub fn FeedbackMessage(comptime F: type) type {
    return struct {
        goal_id: GoalId = .{},
        feedback: F,
    };
}

pub const ClientOptions = struct {
    mapping: service.ServiceMapping = .enhanced,
    goal_qos: qos.QosProfile = qos.services,
    result_qos: qos.QosProfile = qos.services,
    cancel_qos: qos.QosProfile = qos.services,
    feedback_qos: qos.QosProfile = qos.services,
    status_qos: qos.QosProfile = qos.action_status,
};

pub const ServerOptions = struct {
    mapping: service.ServiceMapping = .auto,
    goal_qos: qos.QosProfile = qos.services,
    result_qos: qos.QosProfile = qos.services,
    cancel_qos: qos.QosProfile = qos.services,
    feedback_qos: qos.QosProfile = qos.services,
    status_qos: qos.QosProfile = qos.action_status,
};

/// Client end of a ROS 2 action.
pub fn Client(
    comptime G: type,
    comptime R: type,
    comptime F: type,
    comptime action_type: ActionTypeName,
) type {
    return struct {
        const Self = @This();

        const send_goal_request_type = names.actionServiceTypeName(action_type.package, action_type.name, "SendGoal", "Request_");
        const send_goal_response_type = names.actionServiceTypeName(action_type.package, action_type.name, "SendGoal", "Response_");
        const get_result_request_type = names.actionServiceTypeName(action_type.package, action_type.name, "GetResult", "Request_");
        const get_result_response_type = names.actionServiceTypeName(action_type.package, action_type.name, "GetResult", "Response_");
        const feedback_type_name = names.actionFeedbackTypeName(action_type.package, action_type.name);
        const cancel_request_type = "action_msgs::srv::dds_::CancelGoal_Request_";
        const cancel_response_type = "action_msgs::srv::dds_::CancelGoal_Response_";

        gpa: std.mem.Allocator,
        action_name: []u8,
        goal_client: service.Client(SendGoalRequest(G), SendGoalResponse),
        cancel_client: service.Client(CancelGoalRequest, CancelGoalResponse),
        result_client: service.Client(GetResultRequest, GetResultResponse(R)),
        feedback: pubsub.Subscription(FeedbackMessage(F), feedback_type_name),
        status: pubsub.Subscription(GoalStatusArray, msg.action_msgs.msg.GoalStatusArrayTypeName),

        pub fn init(node: *node_mod.Node, action_name: []const u8, options: ClientOptions) !Self {
            const allocator = node.context.allocator;
            const name_copy = try allocator.dupe(u8, action_name);
            errdefer allocator.free(name_copy);

            const send_goal_name = try std.fmt.allocPrint(allocator, "{s}/_action/send_goal", .{action_name});
            defer allocator.free(send_goal_name);
            var goal_client = try node.createClientTyped(
                SendGoalRequest(G),
                SendGoalResponse,
                send_goal_name,
                send_goal_request_type,
                send_goal_response_type,
                .{ .mapping = options.mapping, .request_qos = options.goal_qos, .response_qos = options.goal_qos },
            );
            errdefer goal_client.deinit();

            const cancel_name = try std.fmt.allocPrint(allocator, "{s}/_action/cancel_goal", .{action_name});
            defer allocator.free(cancel_name);
            var cancel_client = try node.createClientTyped(
                CancelGoalRequest,
                CancelGoalResponse,
                cancel_name,
                cancel_request_type,
                cancel_response_type,
                .{ .mapping = options.mapping, .request_qos = options.cancel_qos, .response_qos = options.cancel_qos },
            );
            errdefer cancel_client.deinit();

            const result_name = try std.fmt.allocPrint(allocator, "{s}/_action/get_result", .{action_name});
            defer allocator.free(result_name);
            var result_client = try node.createClientTyped(
                GetResultRequest,
                GetResultResponse(R),
                result_name,
                get_result_request_type,
                get_result_response_type,
                .{ .mapping = options.mapping, .request_qos = options.result_qos, .response_qos = options.result_qos },
            );
            errdefer result_client.deinit();

            const feedback_topic = try std.fmt.allocPrint(allocator, "{s}/_action/feedback", .{action_name});
            defer allocator.free(feedback_topic);
            var feedback = try node.createSubscription(
                FeedbackMessage(F),
                feedback_type_name,
                feedback_topic,
                options.feedback_qos,
            );
            errdefer feedback.deinit();

            const status_topic = try std.fmt.allocPrint(allocator, "{s}/_action/status", .{action_name});
            defer allocator.free(status_topic);
            var status = try node.createSubscription(
                GoalStatusArray,
                msg.action_msgs.msg.GoalStatusArrayTypeName,
                status_topic,
                options.status_qos,
            );
            errdefer status.deinit();

            return .{
                .gpa = allocator,
                .action_name = name_copy,
                .goal_client = goal_client,
                .cancel_client = cancel_client,
                .result_client = result_client,
                .feedback = feedback,
                .status = status,
            };
        }

        pub fn deinit(self: *Self) void {
            self.status.deinit();
            self.feedback.deinit();
            self.result_client.deinit();
            self.cancel_client.deinit();
            self.goal_client.deinit();
            self.gpa.free(self.action_name);
            self.* = undefined;
        }

        pub fn name(self: *const Self) []const u8 {
            return self.action_name;
        }

        /// Send a goal and wait for the server's acceptance response.
        pub fn sendGoal(self: *Self, goal: G, timeout_ms: i32) !SendGoalResult {
            const goal_id = GoalId.newRandom();
            const response = try self.goal_client.call(.{
                .goal_id = goal_id,
                .goal = goal,
            }, timeout_ms);
            return .{
                .goal_id = goal_id,
                .accepted = response.accepted,
                .stamp = response.stamp,
            };
        }

        /// Cancel one goal. The caller owns `goals_canceling`.
        pub fn cancelGoal(self: *Self, goal_id: GoalId, timeout_ms: i32) !CancelGoalResponse {
            return self.cancel_client.call(.{
                .goal_info = .{ .goal_id = goal_id },
            }, timeout_ms);
        }

        /// Cancel every goal known to the server.
        pub fn cancelAllGoals(self: *Self, timeout_ms: i32) !CancelGoalResponse {
            return self.cancel_client.call(.{
                .goal_info = .{ .goal_id = GoalId.ZERO },
            }, timeout_ms);
        }

        /// Request the final result. The caller owns any variable-length
        /// fields in `result` and should release them with
        /// `ddsz.cdr.freeDecoded(GetResultResponse(R), &response, allocator)`.
        pub fn requestResult(self: *Self, goal_id: GoalId, timeout_ms: i32) !GetResultResponse(R) {
            return self.result_client.call(.{ .goal_id = goal_id }, timeout_ms);
        }

        /// Take one feedback message for `goal_id`, dropping feedback for
        /// other goals. The returned value owns its variable-length fields.
        pub fn takeFeedback(self: *Self, goal_id: GoalId) !?F {
            while (try self.feedback.takeAllocWithInfo(self.gpa)) |sample_value| {
                var sample = sample_value;
                if (!sample.value.goal_id.eql(goal_id)) {
                    sample.deinit(self.gpa);
                    continue;
                }
                return sample.value.feedback;
            }
            return null;
        }

        /// Take one status array. The caller owns the returned slices.
        pub fn takeStatus(self: *Self) !?GoalStatusArray {
            const sample = (try self.status.takeAllocWithInfo(self.gpa)) orelse return null;
            return sample.value;
        }
    };
}

/// Server end of a ROS 2 action.
pub fn Server(
    comptime G: type,
    comptime R: type,
    comptime F: type,
    comptime action_type: ActionTypeName,
) type {
    return struct {
        const Self = @This();

        const send_goal_request_type = names.actionServiceTypeName(action_type.package, action_type.name, "SendGoal", "Request_");
        const send_goal_response_type = names.actionServiceTypeName(action_type.package, action_type.name, "SendGoal", "Response_");
        const get_result_request_type = names.actionServiceTypeName(action_type.package, action_type.name, "GetResult", "Request_");
        const get_result_response_type = names.actionServiceTypeName(action_type.package, action_type.name, "GetResult", "Response_");
        const feedback_type_name = names.actionFeedbackTypeName(action_type.package, action_type.name);
        const cancel_request_type = "action_msgs::srv::dds_::CancelGoal_Request_";
        const cancel_response_type = "action_msgs::srv::dds_::CancelGoal_Response_";

        /// A newly received goal. Release `goal` with `deinit`.
        pub const NewGoal = struct {
            request_id: RequestId,
            goal_id: GoalId,
            goal: G,

            pub fn deinit(self: *NewGoal, gpa: std.mem.Allocator) void {
                ddsz.cdr.freeDecoded(G, &self.goal, gpa);
                self.* = undefined;
            }
        };

        pub const CancelRequest = struct {
            request_id: RequestId,
            goal_info: GoalInfo,
        };

        pub const ResultRequest = struct {
            request_id: RequestId,
            goal_id: GoalId,
        };

        gpa: std.mem.Allocator,
        action_name: []u8,
        goal_server: service.Server(SendGoalRequest(G), SendGoalResponse),
        cancel_server: service.Server(CancelGoalRequest, CancelGoalResponse),
        result_server: service.Server(GetResultRequest, GetResultResponse(R)),
        feedback_pub: pubsub.Publisher(FeedbackMessage(F), feedback_type_name),
        status_pub: pubsub.Publisher(GoalStatusArray, msg.action_msgs.msg.GoalStatusArrayTypeName),

        pub fn init(node: *node_mod.Node, action_name: []const u8, options: ServerOptions) !Self {
            const allocator = node.context.allocator;
            const name_copy = try allocator.dupe(u8, action_name);
            errdefer allocator.free(name_copy);

            const send_goal_name = try std.fmt.allocPrint(allocator, "{s}/_action/send_goal", .{action_name});
            defer allocator.free(send_goal_name);
            var goal_server = try node.createServerTyped(
                SendGoalRequest(G),
                SendGoalResponse,
                send_goal_name,
                send_goal_request_type,
                send_goal_response_type,
                .{ .mapping = options.mapping, .request_qos = options.goal_qos, .response_qos = options.goal_qos },
            );
            errdefer goal_server.deinit();

            const cancel_name = try std.fmt.allocPrint(allocator, "{s}/_action/cancel_goal", .{action_name});
            defer allocator.free(cancel_name);
            var cancel_server = try node.createServerTyped(
                CancelGoalRequest,
                CancelGoalResponse,
                cancel_name,
                cancel_request_type,
                cancel_response_type,
                .{ .mapping = options.mapping, .request_qos = options.cancel_qos, .response_qos = options.cancel_qos },
            );
            errdefer cancel_server.deinit();

            const result_name = try std.fmt.allocPrint(allocator, "{s}/_action/get_result", .{action_name});
            defer allocator.free(result_name);
            var result_server = try node.createServerTyped(
                GetResultRequest,
                GetResultResponse(R),
                result_name,
                get_result_request_type,
                get_result_response_type,
                .{ .mapping = options.mapping, .request_qos = options.result_qos, .response_qos = options.result_qos },
            );
            errdefer result_server.deinit();

            const feedback_topic = try std.fmt.allocPrint(allocator, "{s}/_action/feedback", .{action_name});
            defer allocator.free(feedback_topic);
            var feedback_pub = try node.createPublisher(
                FeedbackMessage(F),
                feedback_type_name,
                feedback_topic,
                options.feedback_qos,
            );
            errdefer feedback_pub.deinit();

            const status_topic = try std.fmt.allocPrint(allocator, "{s}/_action/status", .{action_name});
            defer allocator.free(status_topic);
            var status_pub = try node.createPublisher(
                GoalStatusArray,
                msg.action_msgs.msg.GoalStatusArrayTypeName,
                status_topic,
                options.status_qos,
            );
            errdefer status_pub.deinit();

            return .{
                .gpa = allocator,
                .action_name = name_copy,
                .goal_server = goal_server,
                .cancel_server = cancel_server,
                .result_server = result_server,
                .feedback_pub = feedback_pub,
                .status_pub = status_pub,
            };
        }

        pub fn deinit(self: *Self) void {
            self.status_pub.deinit();
            self.feedback_pub.deinit();
            self.result_server.deinit();
            self.cancel_server.deinit();
            self.goal_server.deinit();
            self.gpa.free(self.action_name);
            self.* = undefined;
        }

        pub fn name(self: *const Self) []const u8 {
            return self.action_name;
        }

        /// Take one queued goal. The caller owns `goal`.
        pub fn receiveGoal(self: *Self) !?NewGoal {
            const request = (try self.goal_server.receiveRequest()) orelse return null;
            return .{
                .request_id = request.request_id,
                .goal_id = request.value.goal_id,
                .goal = request.value.goal,
            };
        }

        pub fn sendGoalResponse(self: *Self, request_id: RequestId, accepted: bool) !void {
            const stamp = time.now();
            try self.goal_server.sendResponse(request_id, .{
                .accepted = accepted,
                .stamp = .{ .sec = stamp.sec, .nanosec = stamp.nanosec },
            });
        }

        pub fn receiveCancelRequest(self: *Self) !?CancelRequest {
            const request = (try self.cancel_server.receiveRequest()) orelse return null;
            return .{
                .request_id = request.request_id,
                .goal_info = request.value.goal_info,
            };
        }

        pub fn sendCancelResponse(self: *Self, request_id: RequestId, response: CancelGoalResponse) !void {
            try self.cancel_server.sendResponse(request_id, response);
        }

        pub fn receiveResultRequest(self: *Self) !?ResultRequest {
            const request = (try self.result_server.receiveRequest()) orelse return null;
            return .{
                .request_id = request.request_id,
                .goal_id = request.value.goal_id,
            };
        }

        pub fn sendResult(self: *Self, request_id: RequestId, status: i8, result: R) !void {
            try self.result_server.sendResponse(request_id, .{
                .status = status,
                .result = result,
            });
        }

        pub fn publishFeedback(self: *Self, goal_id: GoalId, feedback: F) !void {
            try self.feedback_pub.publish(.{ .goal_id = goal_id, .feedback = feedback });
        }

        pub fn publishStatus(self: *Self, statuses: GoalStatusArray) !void {
            try self.status_pub.publish(statuses);
        }
    };
}

test "action type names follow the generated DDS convention" {
    const send_goal = names.actionServiceTypeName("example_interfaces", "Fibonacci", "SendGoal", "Request_");
    try std.testing.expectEqualStrings(
        "example_interfaces::action::dds_::Fibonacci_SendGoal_Request_",
        send_goal,
    );
    const feedback = names.actionFeedbackTypeName("example_interfaces", "Fibonacci");
    try std.testing.expectEqualStrings(
        "example_interfaces::action::dds_::Fibonacci_FeedbackMessage_",
        feedback,
    );
    try std.testing.expect(GoalStatusEnum.isTerminal(GoalStatusEnum.succeeded));
    try std.testing.expect(!GoalStatusEnum.isTerminal(GoalStatusEnum.executing));
}
