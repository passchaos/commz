//! ROS 2 names and their DDS wire-level mangling.
//!
//! Modeled on the Rust `ros2-client` `names.rs`: node names, topic/service
//! names and message/service type names. ROS 2 topics are published on DDS
//! topic `rt/<resolved name>`; services use `rq/` and `rr/`.
const std = @import("std");

pub const NameError = error{
    EmptyName,
    BadCharacter,
    BadSlash,
};

fn validSegment(segment: []const u8) bool {
    if (segment.len == 0) return false;
    if (!(std.ascii.isAlphabetic(segment[0]) or segment[0] == '_')) return false;
    for (segment) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    // ROS 2 reserves double underscores (it is the substitution delimiter).
    return std.mem.indexOf(u8, segment, "__") == null;
}

fn containsSubstitution(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "~{}") != null;
}

/// A ROS 2 node name: an absolute namespace plus a base name.
pub const NodeName = struct {
    namespace: []const u8,
    base_name: []const u8,

    pub fn init(namespace: []const u8, base_name: []const u8) NameError!NodeName {
        if (base_name.len == 0) return error.EmptyName;
        if (!validSegment(base_name)) return error.BadCharacter;
        if (containsSubstitution(namespace) or containsSubstitution(base_name)) return error.BadCharacter;
        if (namespace.len == 0 or namespace[0] != '/') return error.BadSlash;
        if (namespace.len > 1 and namespace[namespace.len - 1] == '/') return error.BadSlash;
        if (namespace.len > 1) {
            var it = std.mem.splitScalar(u8, namespace[1..], '/');
            while (it.next()) |segment| {
                if (!validSegment(segment)) return error.BadCharacter;
            }
        }
        return .{ .namespace = namespace, .base_name = base_name };
    }

    /// `/ns/name`, or `/name` for the root namespace.
    pub fn fullyQualifiedName(self: NodeName, allocator: std.mem.Allocator) ![]u8 {
        if (std.mem.eql(u8, self.namespace, "/")) {
            return std.fmt.allocPrint(allocator, "/{s}", .{self.base_name});
        }
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.namespace, self.base_name });
    }
};

/// A ROS 2 topic or service name, absolute (`/chatter`) or relative
/// (`chatter`, `sensors/imu`). Relative names resolve against the node
/// namespace when the DDS name is computed.
pub const Name = struct {
    allocator: std.mem.Allocator,
    text: []u8,
    absolute: bool,

    pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Name {
        if (text.len == 0) return error.EmptyName;
        if (containsSubstitution(text)) return error.BadCharacter;
        const absolute = text[0] == '/';
        const body = if (absolute) text[1..] else text;
        if (body.len == 0) return error.EmptyName;
        var it = std.mem.splitScalar(u8, body, '/');
        while (it.next()) |segment| {
            if (segment.len == 0) return error.BadSlash;
            if (!validSegment(segment)) return error.BadCharacter;
        }
        const owned = try allocator.dupe(u8, text);
        return .{ .allocator = allocator, .text = owned, .absolute = absolute };
    }

    pub fn deinit(self: *Name) void {
        self.allocator.free(self.text);
        self.* = undefined;
    }

    pub fn isAbsolute(self: Name) bool {
        return self.absolute;
    }

    /// Absolute ROS name with a leading slash.
    pub fn resolve(self: Name, allocator: std.mem.Allocator, node: NodeName) ![]u8 {
        if (self.absolute) return allocator.dupe(u8, self.text);
        if (std.mem.eql(u8, node.namespace, "/")) {
            return std.fmt.allocPrint(allocator, "/{s}", .{self.text});
        }
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ node.namespace, self.text });
    }

    /// DDS wire name: `<kind>/<resolved name without the leading slash><suffix>`.
    /// `kind` is `"rt"` for topics, `"rq"`/`"rr"` for service requests/replies.
    pub fn toDdsName(
        self: Name,
        allocator: std.mem.Allocator,
        kind: []const u8,
        node: NodeName,
        suffix: []const u8,
    ) ![]u8 {
        const resolved = try self.resolve(allocator, node);
        defer allocator.free(resolved);
        return std.fmt.allocPrint(allocator, "{s}/{s}{s}", .{ kind, resolved[1..], suffix });
    }
};

/// `std_msgs/msg/String` -> `std_msgs::msg::dds_::String_`.
pub fn messageTypeName(allocator: std.mem.Allocator, package: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}::msg::dds_::{s}_", .{ package, name });
}

/// `example_interfaces/srv/AddTwoInts` -> `..._Request_`.
pub fn serviceRequestTypeName(allocator: std.mem.Allocator, package: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}::srv::dds_::{s}_Request_", .{ package, name });
}

/// `example_interfaces/srv/AddTwoInts` -> `..._Response_`.
pub fn serviceResponseTypeName(allocator: std.mem.Allocator, package: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}::srv::dds_::{s}_Response_", .{ package, name });
}

/// A ROS 2 service type, split into package and type name.
pub const ServiceTypeName = struct {
    package: []const u8,
    name: []const u8,

    pub fn requestTypeName(self: ServiceTypeName, allocator: std.mem.Allocator) ![]u8 {
        return serviceRequestTypeName(allocator, self.package, self.name);
    }

    pub fn responseTypeName(self: ServiceTypeName, allocator: std.mem.Allocator) ![]u8 {
        return serviceResponseTypeName(allocator, self.package, self.name);
    }
};

/// A ROS 2 action type, split into package and type name.
pub const ActionTypeName = struct {
    package: []const u8,
    name: []const u8,
};

/// Compile-time DDS type name for one action-generated service, for example
/// `example_interfaces::action::dds_::Fibonacci_SendGoal_Request_`.
/// `stem` is `"SendGoal"`, `"GetResult"`, etc.
pub fn actionServiceTypeName(
    comptime package: []const u8,
    comptime name: []const u8,
    comptime stem: []const u8,
    comptime suffix: []const u8,
) []const u8 {
    return std.fmt.comptimePrint("{s}::action::dds_::{s}_{s}_{s}", .{ package, name, stem, suffix });
}

/// Compile-time DDS type name for an action feedback message.
pub fn actionFeedbackTypeName(comptime package: []const u8, comptime name: []const u8) []const u8 {
    return std.fmt.comptimePrint("{s}::action::dds_::{s}_FeedbackMessage_", .{ package, name });
}

test "node names validate and format" {
    const node = try NodeName.init("/robot", "sensors");
    const fqn = try node.fullyQualifiedName(std.testing.allocator);
    defer std.testing.allocator.free(fqn);
    try std.testing.expectEqualStrings("/robot/sensors", fqn);

    const root = try NodeName.init("/", "talker");
    const root_fqn = try root.fullyQualifiedName(std.testing.allocator);
    defer std.testing.allocator.free(root_fqn);
    try std.testing.expectEqualStrings("/talker", root_fqn);

    try std.testing.expectError(error.BadSlash, NodeName.init("robot", "sensors"));
    try std.testing.expectError(error.BadSlash, NodeName.init("/robot/", "sensors"));
    try std.testing.expectError(error.BadCharacter, NodeName.init("/robot", "1sensors"));
}

test "topic names mangle to rt/ names" {
    const node = try NodeName.init("/", "talker");
    const absolute = try Name.parse(std.testing.allocator, "/chatter");
    defer {
        var name = absolute;
        name.deinit();
    }
    const dds = try absolute.toDdsName(std.testing.allocator, "rt", node, "");
    defer std.testing.allocator.free(dds);
    try std.testing.expectEqualStrings("rt/chatter", dds);

    var relative = try Name.parse(std.testing.allocator, "chatter");
    defer relative.deinit();
    const ns_node = try NodeName.init("/robot", "talker");
    const relative_dds = try relative.toDdsName(std.testing.allocator, "rt", ns_node, "");
    defer std.testing.allocator.free(relative_dds);
    try std.testing.expectEqualStrings("rt/robot/chatter", relative_dds);

    var service = try Name.parse(std.testing.allocator, "/add_two_ints");
    defer service.deinit();
    const request = try service.toDdsName(std.testing.allocator, "rq", node, "Request");
    defer std.testing.allocator.free(request);
    try std.testing.expectEqualStrings("rq/add_two_intsRequest", request);
}

test "type names match the ROS 2 DDS convention" {
    const message = try messageTypeName(std.testing.allocator, "std_msgs", "String");
    defer std.testing.allocator.free(message);
    try std.testing.expectEqualStrings("std_msgs::msg::dds_::String_", message);

    const request = try serviceRequestTypeName(std.testing.allocator, "example_interfaces", "AddTwoInts");
    defer std.testing.allocator.free(request);
    try std.testing.expectEqualStrings("example_interfaces::srv::dds_::AddTwoInts_Request_", request);

    const response = try serviceResponseTypeName(std.testing.allocator, "example_interfaces", "AddTwoInts");
    defer std.testing.allocator.free(response);
    try std.testing.expectEqualStrings("example_interfaces::srv::dds_::AddTwoInts_Response_", response);
}
