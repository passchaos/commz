//! ROS 2 client library for Zig, modeled on the Rust `ros2-client` crate and
//! built on the ddsz DDS implementation.
//!
//! ```zig
//! var context = try ros2.Context.init(allocator, .{});
//! defer context.deinit();
//! var node = try context.newNode(try ros2.NodeName.init("/", "talker"), .{});
//! defer node.deinit();
//! var publisher = try node.createPublisher(
//!     ros2.msg.std_msgs.msg.String,
//!     ros2.msg.std_msgs.msg.StringTypeName,
//!     "/chatter",
//!     ros2.qos.publisher_default,
//! );
//! defer publisher.deinit();
//! try publisher.publish(.{ .data = .{ .value = "hello" } });
//! ```
const std = @import("std");
pub const ddsz = @import("ddsz");

pub const action = @import("action.zig");
pub const names = @import("names.zig");
pub const qos = @import("qos.zig");
pub const time = @import("time.zig");
pub const msg = @import("msg.zig");
pub const msg_gen = @import("msg_gen.zig");
pub const graph = @import("graph.zig");
pub const message_info = @import("message_info.zig");
pub const parameters = @import("parameters.zig");
pub const pubsub = @import("pubsub.zig");
pub const service = @import("service.zig");
pub const context = @import("context.zig");
pub const node = @import("node.zig");
pub const rosout = @import("rosout.zig");

pub const Context = context.Context;
pub const ContextOptions = context.ContextOptions;
pub const Node = node.Node;
pub const NodeOptions = node.NodeOptions;
pub const NodeName = names.NodeName;
pub const Name = names.Name;
pub const ServiceTypeName = names.ServiceTypeName;
pub const QosProfile = qos.QosProfile;
pub const Time = time.Time;
pub const Duration = time.Duration;
pub const MessageInfo = message_info.MessageInfo;
pub const Gid = message_info.Gid;
pub const RequestId = service.RequestId;
pub const RmwRequestId = service.RmwRequestId;
pub const ServiceMapping = service.ServiceMapping;
pub const ActionTypeName = names.ActionTypeName;
pub const GoalId = action.GoalId;
pub const GoalStatus = action.GoalStatus;
pub const GoalStatusArray = action.GoalStatusArray;
pub const ParameterValue = parameters.Value;

pub const DEFAULT_PUBLISHER_QOS: QosProfile = qos.publisher_default;
pub const DEFAULT_SUBSCRIPTION_QOS: QosProfile = qos.subscription_default;

test {
    std.testing.refAllDecls(@This());
}
