//! ROS 2 context: one ddsz DomainParticipant shared by the context's nodes.
const std = @import("std");
const ddsz = @import("ddsz");
const graph = @import("graph.zig");
const names = @import("names.zig");
const node_mod = @import("node.zig");

pub const ContextOptions = struct {
    /// ROS domain id. `null` uses 0; use `domainFromEnvironment` to honor
    /// `ROS_DOMAIN_ID` like the Rust ros2-client.
    domain_id: ?u32 = null,
    name: []const u8 = "ros2_client",
    interface_ip: [4]u8 = .{ 0, 0, 0, 0 },
    receive_buffer_bytes: u32 = 8 * 1024 * 1024,
    app_thread_data_poll: bool = true,
    /// Start the background reactor thread. Disable for single-threaded
    /// event loops that drive `Context.step` themselves.
    start_reactor: bool = true,
    /// SPDP announcement period. One second matches ROS 2 discovery latency
    /// and makes newly created endpoints visible quickly.
    announce_interval_ms: u64 = 1000,
    /// Participant lease duration.
    lease_duration_ms: u64 = 10_000,

    pub fn domainFromEnvironment(environ: std.process.Environ) ?u32 {
        const text = environ.getPosix("ROS_DOMAIN_ID") orelse return null;
        const value = std.fmt.parseInt(u32, std.mem.trim(u8, text, " \t\r\n"), 10) catch return null;
        // RTPS ports are PB + DG*domain; domains above 232 overflow u16 ports.
        return if (value <= 232) value else null;
    }

    /// Options with `domain_id` taken from `ROS_DOMAIN_ID` when present.
    pub fn fromEnvironment(environ: std.process.Environ) ContextOptions {
        var options = ContextOptions{};
        options.domain_id = domainFromEnvironment(environ);
        return options;
    }
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    participant: *ddsz.Participant,
    domain_id: u32,
    started: bool = false,
    local_graph: graph.LocalRegistry,

    pub fn init(allocator: std.mem.Allocator, options: ContextOptions) !Context {
        const domain = options.domain_id orelse 0;
        const participant = try allocator.create(ddsz.Participant);
        errdefer allocator.destroy(participant);
        participant.* = try ddsz.Participant.init(allocator, .{
            .domain_id = domain,
            .name = options.name,
            .interface_ip = options.interface_ip,
            .receive_buffer_bytes = options.receive_buffer_bytes,
            .app_thread_data_poll = options.app_thread_data_poll,
            .announce_interval_ms = options.announce_interval_ms,
            .lease_duration_ms = options.lease_duration_ms,
        });
        errdefer participant.deinit();
        if (options.start_reactor) try participant.start();
        return .{
            .allocator = allocator,
            .participant = participant,
            .domain_id = domain,
            .started = options.start_reactor,
            .local_graph = graph.LocalRegistry.init(allocator),
        };
    }

    pub fn deinit(self: *Context) void {
        if (self.started) self.participant.stop();
        self.local_graph.deinit();
        self.participant.deinit();
        self.allocator.destroy(self.participant);
        self.* = undefined;
    }

    pub fn newNode(self: *Context, node_name: names.NodeName, options: node_mod.NodeOptions) !node_mod.Node {
        return node_mod.Node.init(self, node_name, options);
    }

    /// Run one event-loop step. With the background reactor running this
    /// drains user data on the calling thread and sleeps briefly; discovery,
    /// timers and SEDP remain owned by the reactor, avoiding concurrent
    /// control-plane processing. Without a reactor it drives the full event
    /// loop for `timeout_ms`.
    pub fn step(self: *Context, timeout_ms: i32) !void {
        if (self.participant.reactorRunning()) {
            _ = self.participant.pollUserData();
            const sleep_ms: u64 = if (timeout_ms == 0)
                0
            else if (timeout_ms < 0)
                1
            else
                @intCast(@min(timeout_ms, 5));
            if (sleep_ms != 0) ddsz.transport.sleepMs(sleep_ms);
            return;
        }
        try self.participant.step(timeout_ms);
    }

    pub fn domainId(self: *const Context) u32 {
        return self.domain_id;
    }

    /// Fully-qualified names of nodes created in this process.
    pub fn nodeNames(self: *Context, allocator: std.mem.Allocator) ![][]u8 {
        return self.local_graph.nodeNames(allocator);
    }

    pub fn freeNodeNames(allocator: std.mem.Allocator, node_names: [][]u8) void {
        graph.LocalRegistry.freeNodeNames(allocator, node_names);
    }

    /// Topics visible in this domain: local endpoints plus remote SEDP
    /// discoveries, with `rt/` stripped to ROS names. Release with
    /// `freeTopics`.
    pub fn topics(self: *Context, allocator: std.mem.Allocator) ![]graph.TopicInfo {
        var list: std.ArrayListUnmanaged(graph.TopicInfo) = .empty;
        errdefer graph.LocalRegistry.freeTopics(allocator, list.items);
        var index: std.StringHashMapUnmanaged(usize) = .empty;
        defer index.deinit(allocator);

        const local = try self.local_graph.topicSnapshot(allocator);
        defer graph.LocalRegistry.freeTopics(allocator, local);
        for (local) |topic| {
            const ros_name = try rosTopicName(allocator, topic.name);
            defer allocator.free(ros_name);
            try appendTopic(allocator, &list, &index, ros_name, topic.type_name, topic.publisher_count, topic.subscription_count);
        }

        const remote = try self.participant.discoveredTopics(allocator);
        defer ddsz.dds.participant.Participant.freeDiscoveredTopics(allocator, remote);
        for (remote) |topic| {
            if (!std.mem.startsWith(u8, topic.name, "rt/")) continue;
            const ros_name = try rosTopicName(allocator, topic.name);
            if (index.get(ros_name)) |position| {
                allocator.free(ros_name);
                list.items[position].publisher_count += topic.writer_count;
                list.items[position].subscription_count += topic.reader_count;
                continue;
            }
            defer allocator.free(ros_name);
            try appendTopic(allocator, &list, &index, ros_name, topic.type_name, topic.writer_count, topic.reader_count);
        }
        return list.toOwnedSlice(allocator);
    }

    pub fn freeTopics(allocator: std.mem.Allocator, topic_list: []graph.TopicInfo) void {
        graph.LocalRegistry.freeTopics(allocator, topic_list);
    }

    /// Number of publishers or subscriptions on one absolute ROS topic name,
    /// counting local endpoints and remote discoveries.
    pub fn endpointCount(self: *Context, ros_name: []const u8, publishers: bool) usize {
        const allocator = self.allocator;
        const topic_list = self.topics(allocator) catch return 0;
        defer Context.freeTopics(allocator, topic_list);
        for (topic_list) |topic| {
            if (!std.mem.eql(u8, topic.name, ros_name)) continue;
            return if (publishers) topic.publisher_count else topic.subscription_count;
        }
        return 0;
    }
};

/// `rt/chatter` -> `/chatter`. Other DDS prefixes are returned unchanged.
fn rosTopicName(allocator: std.mem.Allocator, dds_name: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, dds_name, "rt/")) {
        return std.fmt.allocPrint(allocator, "/{s}", .{dds_name[3..]});
    }
    return allocator.dupe(u8, dds_name);
}

/// Append one topic, transferring ownership only on success.
fn appendTopic(
    allocator: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(graph.TopicInfo),
    index: *std.StringHashMapUnmanaged(usize),
    name: []const u8,
    type_name: []const u8,
    publisher_count: usize,
    subscription_count: usize,
) !void {
    const name_copy = try allocator.dupe(u8, name);
    const type_copy = allocator.dupe(u8, type_name) catch |err| {
        allocator.free(name_copy);
        return err;
    };
    list.append(allocator, .{
        .name = name_copy,
        .type_name = type_copy,
        .publisher_count = publisher_count,
        .subscription_count = subscription_count,
    }) catch |err| {
        allocator.free(name_copy);
        allocator.free(type_copy);
        return err;
    };
    index.put(allocator, name_copy, list.items.len - 1) catch |err| {
        _ = list.pop();
        allocator.free(name_copy);
        allocator.free(type_copy);
        return err;
    };
}

test "DDS topic names map to ROS names" {
    const name = try rosTopicName(std.testing.allocator, "rt/chatter");
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("/chatter", name);

    const nested = try rosTopicName(std.testing.allocator, "rt/robot/imu");
    defer std.testing.allocator.free(nested);
    try std.testing.expectEqualStrings("/robot/imu", nested);
}
