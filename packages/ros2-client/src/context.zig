//! ROS 2 context: one ddsz DomainParticipant shared by the context's nodes.
const std = @import("std");
const ddsz = @import("ddsz");
const graph = @import("graph.zig");
const msg = @import("msg.zig");
const names = @import("names.zig");
const node_mod = @import("node.zig");
const pubsub = @import("pubsub.zig");
const qos = @import("qos.zig");

const DiscoveryPublisher = pubsub.Publisher(
    msg.rmw_dds_common.msg.ParticipantEntitiesInfo,
    msg.rmw_dds_common.msg.ParticipantEntitiesInfoTypeName,
);
const DiscoverySubscription = pubsub.Subscription(
    msg.rmw_dds_common.msg.ParticipantEntitiesInfo,
    msg.rmw_dds_common.msg.ParticipantEntitiesInfoTypeName,
);

pub const ContextOptions = struct {
    /// ROS domain id. `null` uses 0; use `domainFromEnvironment` to honor
    /// `ROS_DOMAIN_ID` like the Rust ros2-client.
    domain_id: ?u32 = null,
    name: []const u8 = "ros2_client",
    interface_ip: [4]u8 = .{ 0, 0, 0, 0 },
    bind_ipv4_interface: bool = false,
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
    /// Enable the ddsz same-host shared-memory user-data fast path. Only use
    /// when every same-host peer also enables it.
    local_ipc: bool = false,
    /// Local IPC registry directory; null uses the ddsz default.
    local_ipc_registry_dir: ?[]const u8 = null,
    local_ipc_max_payload: u32 = 64 * 1024,
    local_ipc_block_budget: u64 = 64 * 1024 * 1024,
    local_ipc_total_budget: u64 = 256 * 1024 * 1024,
    local_ipc_zero_copy_threshold: u32 = 4096,
    local_ipc_lean: bool = false,
    local_ipc_grow: bool = false,
    /// Publish/subscribe `ros_discovery_info` for ROS node graph visibility.
    enable_ros_discovery: bool = true,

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
    /// ROS GID of this participant (Humble 24-byte form).
    discovery_gid: [24]u8 = [_]u8{0} ** 24,
    discovery_pub: ?DiscoveryPublisher = null,
    discovery_sub: ?DiscoverySubscription = null,
    /// Remote nodes seen on `ros_discovery_info`, keyed by FQN and tagged
    /// with the owning participant GID.
    remote_nodes: std.StringHashMapUnmanaged([24]u8) = .empty,
    /// Local nodes and their advertised endpoint GIDs. Keys borrow each
    /// entry's `fqn`.
    discovery_nodes: std.StringHashMapUnmanaged(*graph.NodeDiscovery) = .empty,

    pub fn init(allocator: std.mem.Allocator, options: ContextOptions) !Context {
        const domain = options.domain_id orelse 0;
        const participant = try allocator.create(ddsz.Participant);
        errdefer allocator.destroy(participant);
        participant.* = try ddsz.Participant.init(allocator, .{
            .domain_id = domain,
            .name = options.name,
            .interface_ip = options.interface_ip,
            .bind_ipv4_interface = options.bind_ipv4_interface,
            .receive_buffer_bytes = options.receive_buffer_bytes,
            .app_thread_data_poll = options.app_thread_data_poll,
            .announce_interval_ms = options.announce_interval_ms,
            .lease_duration_ms = options.lease_duration_ms,
            .local_ipc = options.local_ipc,
            .local_ipc_registry_dir = options.local_ipc_registry_dir,
            .local_ipc_max_payload = options.local_ipc_max_payload,
            .local_ipc_block_budget = options.local_ipc_block_budget,
            .local_ipc_total_budget = options.local_ipc_total_budget,
            .local_ipc_zero_copy_threshold = options.local_ipc_zero_copy_threshold,
            .local_ipc_lean = options.local_ipc_lean,
            .local_ipc_grow = options.local_ipc_grow,
        });
        errdefer participant.deinit();
        if (options.start_reactor) try participant.start();

        var discovery_pub: ?DiscoveryPublisher = null;
        var discovery_sub: ?DiscoverySubscription = null;
        if (options.enable_ros_discovery) {
            discovery_pub = try DiscoveryPublisher.init(participant, "ros_discovery_info", qos.ros_discovery_writer);
            errdefer if (discovery_pub) |*publisher| publisher.deinit();
            discovery_sub = try DiscoverySubscription.init(participant, "ros_discovery_info", qos.ros_discovery_reader);
            errdefer if (discovery_sub) |*subscription| subscription.deinit();
        }
        return .{
            .allocator = allocator,
            .participant = participant,
            .domain_id = domain,
            .started = options.start_reactor,
            .local_graph = graph.LocalRegistry.init(allocator),
            .discovery_gid = participantGid(participant),
            .discovery_pub = discovery_pub,
            .discovery_sub = discovery_sub,
        };
    }

    pub fn deinit(self: *Context) void {
        if (self.started) self.participant.stop();
        if (self.discovery_sub) |*subscription| subscription.deinit();
        if (self.discovery_pub) |*publisher| publisher.deinit();
        var it = self.remote_nodes.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.remote_nodes.deinit(self.allocator);
        self.discovery_nodes.deinit(self.allocator);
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
            self.pollDiscovery();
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
        self.pollDiscovery();
    }

    pub fn domainId(self: *const Context) u32 {
        return self.domain_id;
    }

    /// Fully-qualified names of local and remotely discovered ROS nodes.
    pub fn nodeNames(self: *Context, allocator: std.mem.Allocator) ![][]u8 {
        self.pollDiscovery();
        var list: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (list.items) |name| allocator.free(name);
            list.deinit(allocator);
        }
        const local = try self.local_graph.nodeNames(allocator);
        defer graph.LocalRegistry.freeNodeNames(allocator, local);
        for (local) |name| try appendOwnedName(allocator, &list, name);
        var it = self.remote_nodes.keyIterator();
        while (it.next()) |name| {
            var duplicate = false;
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing, name.*)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) try appendOwnedName(allocator, &list, name.*);
        }
        return list.toOwnedSlice(allocator);
    }

    /// Register a node's endpoint GID table for `ros_discovery_info`.
    pub fn registerNodeDiscovery(self: *Context, entry: *graph.NodeDiscovery) void {
        self.discovery_nodes.put(self.allocator, entry.fqn, entry) catch return;
        self.publishDiscovery();
    }

    pub fn unregisterNodeDiscovery(self: *Context, fqn: []const u8) void {
        _ = self.discovery_nodes.remove(fqn);
        self.publishDiscovery();
    }

    /// Publish this participant's local node table on `ros_discovery_info`.
    /// Called when nodes or their advertised endpoints change.
    pub fn publishDiscovery(self: *Context) void {
        const publisher = if (self.discovery_pub) |*value| value else return;
        const allocator = self.allocator;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const tmp = arena.allocator();

        const infos = tmp.alloc(msg.rmw_dds_common.msg.NodeEntitiesInfo, self.discovery_nodes.count()) catch return;
        var index: usize = 0;
        var it = self.discovery_nodes.valueIterator();
        while (it.next()) |entry_ptr| : (index += 1) {
            const entry = entry_ptr.*;
            const parts = splitNodeName(entry.fqn);
            const readers = tmp.alloc(msg.rmw_dds_common.msg.Gid, entry.readers.items.len) catch return;
            for (entry.readers.items, 0..) |gid, i| readers[i] = .{ .data = gid };
            const writers = tmp.alloc(msg.rmw_dds_common.msg.Gid, entry.writers.items.len) catch return;
            for (entry.writers.items, 0..) |gid, i| writers[i] = .{ .data = gid };
            infos[index] = .{
                .node_namespace = .{ .value = parts.namespace },
                .node_name = .{ .value = parts.name },
                .reader_gid_seq = readers,
                .writer_gid_seq = writers,
            };
        }
        publisher.publish(.{
            .gid = .{ .data = self.discovery_gid },
            .node_entities_info_seq = infos,
        }) catch {};
    }

    /// Drain queued `ros_discovery_info` messages and update the remote node
    /// table.
    pub fn pollDiscovery(self: *Context) void {
        const subscription = if (self.discovery_sub) |*value| value else return;
        const allocator = self.allocator;
        while (subscription.takeAllocWithInfo(allocator) catch null) |sample_value| {
            var sample = sample_value;
            defer sample.deinit(allocator);
            if (std.mem.eql(u8, &sample.value.gid.data, &self.discovery_gid)) continue;
            self.applyRemoteDiscovery(sample.value);
        }
    }

    fn applyRemoteDiscovery(self: *Context, info: msg.rmw_dds_common.msg.ParticipantEntitiesInfo) void {
        const allocator = self.allocator;
        const gid = info.gid.data;

        // A participant republishes its complete node list, so replace its
        // previous entries.
        var stale: std.ArrayListUnmanaged([]const u8) = .empty;
        defer stale.deinit(allocator);
        var it = self.remote_nodes.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, &entry.value_ptr.*, &gid)) {
                stale.append(allocator, entry.key_ptr.*) catch {};
            }
        }
        for (stale.items) |key| {
            if (self.remote_nodes.fetchRemove(key)) |removed| allocator.free(removed.key);
        }

        for (info.node_entities_info_seq) |node| {
            const fqn = formatNodeName(allocator, node.node_namespace.value, node.node_name.value) catch continue;
            if (self.remote_nodes.contains(fqn)) {
                allocator.free(fqn);
                continue;
            }
            self.remote_nodes.put(allocator, fqn, gid) catch {
                allocator.free(fqn);
            };
        }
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

fn participantGid(participant: *ddsz.Participant) [24]u8 {
    var gid = [_]u8{0} ** 24;
    const guid = ddsz.rtps.types.Guid.init(participant.guidPrefix(), ddsz.rtps.types.EntityId.participant);
    const bytes = guid.toBytes();
    @memcpy(gid[0..16], &bytes);
    return gid;
}

fn splitNodeName(fqn: []const u8) struct { namespace: []const u8, name: []const u8 } {
    const slash = std.mem.lastIndexOfScalar(u8, fqn, '/') orelse
        return .{ .namespace = "/", .name = fqn };
    if (slash == 0) return .{ .namespace = "/", .name = fqn[1..] };
    return .{ .namespace = fqn[0..slash], .name = fqn[slash + 1 ..] };
}

fn formatNodeName(allocator: std.mem.Allocator, namespace: []const u8, name: []const u8) ![]u8 {
    if (namespace.len == 0 or std.mem.eql(u8, namespace, "/")) {
        return std.fmt.allocPrint(allocator, "/{s}", .{name});
    }
    if (namespace[namespace.len - 1] == '/') {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ namespace, name });
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ namespace, name });
}

fn appendOwnedName(
    allocator: std.mem.Allocator,
    list: *std.ArrayListUnmanaged([]u8),
    name: []const u8,
) !void {
    const copy = try allocator.dupe(u8, name);
    errdefer allocator.free(copy);
    try list.append(allocator, copy);
}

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
