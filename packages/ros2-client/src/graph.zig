//! Local ROS 2 graph bookkeeping: nodes and topic endpoints created by this
//! process. Remote topics come from ddsz SEDP discovery; remote node names
//! need the `ros_discovery_info` protocol, which is not implemented yet.
const std = @import("std");

pub const EndpointKind = enum { publisher, subscription };

/// A topic visible in the graph.
pub const TopicInfo = struct {
    /// ROS name, for example `/chatter`.
    name: []u8,
    /// DDS type name, for example `std_msgs::msg::dds_::String_`.
    type_name: []u8,
    publisher_count: usize = 0,
    subscription_count: usize = 0,
};

const LocalTopic = struct {
    name: []u8,
    type_name: []u8,
    publishers: usize = 0,
    subscriptions: usize = 0,
};

/// Thread-safe registry of local nodes and topic endpoints.
pub const LocalRegistry = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    nodes: std.ArrayListUnmanaged([]u8) = .empty,
    topics: std.ArrayListUnmanaged(LocalTopic) = .empty,

    pub fn init(allocator: std.mem.Allocator) LocalRegistry {
        return .{ .allocator = allocator };
    }

    fn lock(self: *LocalRegistry) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn deinit(self: *LocalRegistry) void {
        for (self.nodes.items) |name| self.allocator.free(name);
        self.nodes.deinit(self.allocator);
        for (self.topics.items) |topic| {
            self.allocator.free(topic.name);
            self.allocator.free(topic.type_name);
        }
        self.topics.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn registerNode(self: *LocalRegistry, fqn: []const u8) !void {
        const copy = try self.allocator.dupe(u8, fqn);
        errdefer self.allocator.free(copy);
        self.lock();
        defer self.mutex.unlock();
        try self.nodes.append(self.allocator, copy);
    }

    pub fn unregisterNode(self: *LocalRegistry, fqn: []const u8) void {
        self.lock();
        defer self.mutex.unlock();
        for (self.nodes.items, 0..) |name, i| {
            if (std.mem.eql(u8, name, fqn)) {
                self.allocator.free(name);
                _ = self.nodes.swapRemove(i);
                return;
            }
        }
    }

    /// Copy the fully-qualified names of all live local nodes.
    pub fn nodeNames(self: *LocalRegistry, allocator: std.mem.Allocator) ![][]u8 {
        self.lock();
        defer self.mutex.unlock();
        const names = try allocator.alloc([]u8, self.nodes.items.len);
        var filled: usize = 0;
        errdefer {
            for (names[0..filled]) |name| allocator.free(name);
            allocator.free(names);
        }
        for (self.nodes.items) |name| {
            names[filled] = try allocator.dupe(u8, name);
            filled += 1;
        }
        return names;
    }

    pub fn freeNodeNames(allocator: std.mem.Allocator, names: [][]u8) void {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }

    pub fn addEndpoint(self: *LocalRegistry, dds_name: []const u8, type_name: []const u8, kind: EndpointKind) !void {
        self.lock();
        defer self.mutex.unlock();
        for (self.topics.items) |*topic| {
            if (std.mem.eql(u8, topic.name, dds_name)) {
                switch (kind) {
                    .publisher => topic.publishers += 1,
                    .subscription => topic.subscriptions += 1,
                }
                return;
            }
        }
        const name_copy = try self.allocator.dupe(u8, dds_name);
        errdefer self.allocator.free(name_copy);
        const type_copy = try self.allocator.dupe(u8, type_name);
        errdefer self.allocator.free(type_copy);
        try self.topics.append(self.allocator, .{
            .name = name_copy,
            .type_name = type_copy,
            .publishers = if (kind == .publisher) 1 else 0,
            .subscriptions = if (kind == .subscription) 1 else 0,
        });
    }

    pub fn removeEndpoint(self: *LocalRegistry, dds_name: []const u8, kind: EndpointKind) void {
        self.lock();
        defer self.mutex.unlock();
        for (self.topics.items, 0..) |*topic, i| {
            if (!std.mem.eql(u8, topic.name, dds_name)) continue;
            switch (kind) {
                .publisher => topic.publishers -|= 1,
                .subscription => topic.subscriptions -|= 1,
            }
            if (topic.publishers == 0 and topic.subscriptions == 0) {
                self.allocator.free(topic.name);
                self.allocator.free(topic.type_name);
                _ = self.topics.swapRemove(i);
            }
            return;
        }
    }

    /// Copy the local topic table. The names are DDS topic names (`rt/...`).
    pub fn topicSnapshot(self: *LocalRegistry, allocator: std.mem.Allocator) ![]TopicInfo {
        self.lock();
        defer self.mutex.unlock();
        const topics = try allocator.alloc(TopicInfo, self.topics.items.len);
        var filled: usize = 0;
        errdefer {
            for (topics[0..filled]) |topic| {
                allocator.free(topic.name);
                allocator.free(topic.type_name);
            }
            allocator.free(topics);
        }
        for (self.topics.items) |topic| {
            const name = try allocator.dupe(u8, topic.name);
            errdefer allocator.free(name);
            const type_name = try allocator.dupe(u8, topic.type_name);
            topics[filled] = .{
                .name = name,
                .type_name = type_name,
                .publisher_count = topic.publishers,
                .subscription_count = topic.subscriptions,
            };
            filled += 1;
        }
        return topics;
    }

    pub fn freeTopics(allocator: std.mem.Allocator, topics: []TopicInfo) void {
        for (topics) |topic| {
            allocator.free(topic.name);
            allocator.free(topic.type_name);
        }
        allocator.free(topics);
    }
};

test "registry tracks nodes and endpoint counts" {
    var registry = LocalRegistry.init(std.testing.allocator);
    defer registry.deinit();

    try registry.registerNode("/talker");
    try registry.registerNode("/listener");
    const names = try registry.nodeNames(std.testing.allocator);
    defer LocalRegistry.freeNodeNames(std.testing.allocator, names);
    try std.testing.expectEqual(@as(usize, 2), names.len);

    try registry.addEndpoint("rt/chatter", "std_msgs::msg::dds_::String_", .publisher);
    try registry.addEndpoint("rt/chatter", "std_msgs::msg::dds_::String_", .subscription);
    const topics = try registry.topicSnapshot(std.testing.allocator);
    defer LocalRegistry.freeTopics(std.testing.allocator, topics);
    try std.testing.expectEqual(@as(usize, 1), topics.len);
    try std.testing.expectEqual(@as(usize, 1), topics[0].publisher_count);
    try std.testing.expectEqual(@as(usize, 1), topics[0].subscription_count);

    registry.removeEndpoint("rt/chatter", .publisher);
    registry.removeEndpoint("rt/chatter", .subscription);
    const empty = try registry.topicSnapshot(std.testing.allocator);
    defer LocalRegistry.freeTopics(std.testing.allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    registry.unregisterNode("/talker");
    const remaining = try registry.nodeNames(std.testing.allocator);
    defer LocalRegistry.freeNodeNames(std.testing.allocator, remaining);
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("/listener", remaining[0]);
}

/// GID lists published for one node on `ros_discovery_info`.
pub const NodeDiscovery = struct {
    fqn: []u8,
    readers: std.ArrayListUnmanaged([24]u8) = .empty,
    writers: std.ArrayListUnmanaged([24]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, fqn: []const u8) !NodeDiscovery {
        return .{ .fqn = try allocator.dupe(u8, fqn) };
    }

    pub fn deinit(self: *NodeDiscovery, allocator: std.mem.Allocator) void {
        allocator.free(self.fqn);
        self.readers.deinit(allocator);
        self.writers.deinit(allocator);
        self.* = undefined;
    }

    fn gid(guid: [16]u8) [24]u8 {
        var out = [_]u8{0} ** 24;
        @memcpy(out[0..16], &guid);
        return out;
    }

    pub fn addReader(self: *NodeDiscovery, allocator: std.mem.Allocator, guid: [16]u8) !void {
        try self.readers.append(allocator, gid(guid));
    }

    pub fn addWriter(self: *NodeDiscovery, allocator: std.mem.Allocator, guid: [16]u8) !void {
        try self.writers.append(allocator, gid(guid));
    }
};
