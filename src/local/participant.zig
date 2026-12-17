//! Participant owns the topics it creates and keeps their pointers stable for
//! publishers/subscribers. Cross-process attachment is explicit: a participant
//! can adopt a segment descriptor received through `ipc.control`.

const std = @import("std");
const ipc = @import("ipc");
const discovery = @import("discovery");
const types = ipc.core.types;
const qos_mod = ipc.core.qos;
const Topic = ipc.shm.topic.Topic;
const topic_mod = ipc.shm.topic;
const broker_mod = discovery.broker;
const fs_registry = discovery.fs_registry;

pub const Options = struct {
    name: []const u8 = "commz",
    id: types.ParticipantId = 0,
    /// Optional discovery broker. When set, `createOrOpenTopic` registers new
    /// topics and opens existing ones by name, and `deinit` unregisters them.
    broker_path: ?[]const u8 = null,
    /// Optional daemonless filesystem registry directory. Takes precedence
    /// over `broker_path` for `createOrOpenTopic`.
    registry_dir: ?[]const u8 = null,
};

pub const Error = error{
    InvalidName,
    TooManyTopics,
} || topic_mod.Error;

const Registration = struct {
    topic: *Topic,
    /// Broker used for this registration. Null for filesystem-registry topics
    /// (the participant's `registry_dir` is authoritative) or unregistered
    /// attached topics.
    broker_path: ?[]const u8 = null,
};

pub const Participant = struct {
    allocator: std.mem.Allocator,
    id: types.ParticipantId,
    name: []const u8,
    broker_path: ?[]const u8 = null,
    registry_dir: ?[]const u8 = null,
    topics: std.ArrayList(*Topic) = .empty,
    /// Topics this participant registered with a discovery backend. Only these
    /// are unregistered on deinit/destroy; attached topics belong to their
    /// creator.
    registered: std.ArrayList(Registration) = .empty,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Participant {
        if (!types.validName(options.name, types.Limits.max_name_len)) return error.InvalidName;
        const id = if (options.id != 0) options.id else @as(u32, @truncate(ipc.platform.epochNanos()));
        return .{
            .allocator = allocator,
            .id = id,
            .name = options.name,
            .broker_path = options.broker_path,
            .registry_dir = options.registry_dir,
        };
    }

    pub fn deinit(self: *Participant) void {
        if (self.registry_dir) |dir| {
            const registry = fs_registry.Registry.init(self.allocator, dir);
            for (self.registered.items) |registration| {
                _ = registry.retire(registration.topic.name(), registration.topic.segmentId(), registration.topic.header.generation);
            }
        } else {
            var active_path: ?[]const u8 = null;
            var session: ?broker_mod.Session = null;
            defer {
                if (session) |*open| open.deinit();
            }
            for (self.registered.items) |registration| {
                const path = registration.broker_path orelse continue;
                if (active_path == null or !std.mem.eql(u8, active_path.?, path)) {
                    if (session) |*open| {
                        open.deinit();
                        session = null;
                    }
                    active_path = path;
                    session = broker_mod.Session.connect(path) catch null;
                }
                if (session) |*open| _ = open.unregisterTopic(registration.topic) catch false;
            }
        }
        for (self.topics.items) |topic| topic.deinit();
        self.registered.deinit(self.allocator);
        self.topics.deinit(self.allocator);
    }

    pub fn createTopic(self: *Participant, config: topic_mod.CreateConfig) Error!*Topic {
        if (!types.validName(config.name, types.Limits.max_name_len)) return error.InvalidName;
        if (self.topics.items.len >= types.Limits.max_segments_per_participant) return error.TooManyTopics;
        const topic = try Topic.create(self.allocator, config);
        errdefer topic.deinit();
        try self.topics.append(self.allocator, topic);
        return topic;
    }

    pub fn attachTopic(self: *Participant, fd: std.posix.fd_t, qos: qos_mod.Qos) Error!*Topic {
        if (self.topics.items.len >= types.Limits.max_segments_per_participant) return error.TooManyTopics;
        const topic = try Topic.attach(self.allocator, fd, qos);
        errdefer topic.deinit();
        try self.topics.append(self.allocator, topic);
        return topic;
    }

    /// Register a topic with the local discovery broker so peers can find it
    /// by name instead of receiving an out-of-band descriptor.
    pub fn registerTopic(self: *Participant, topic: *Topic, broker_path: []const u8) !void {
        const client = broker_mod.Client.init(broker_path);
        try self.registered.ensureUnusedCapacity(self.allocator, 1);
        try client.registerTopic(topic);
        self.registered.appendAssumeCapacity(.{ .topic = topic, .broker_path = broker_path });
    }

    /// Look up, attach and adopt a topic by name. The caller can then call
    /// `Topic.subscribe()` for a fan-out subscriber slot.
    pub fn openTopic(
        self: *Participant,
        name: []const u8,
        broker_path: []const u8,
        qos: qos_mod.Qos,
    ) !*Topic {
        const client = broker_mod.Client.init(broker_path);
        const topic = (try client.openTopic(self.allocator, name, qos)) orelse return error.TopicNotFound;
        errdefer topic.deinit();
        try self.topics.append(self.allocator, topic);
        return topic;
    }

    /// Create a topic or attach the existing one with the same name. This is
    /// the dynamic multi-process path: the first participant registers the
    /// segment with the broker, later participants attach it. The creation
    /// race is resolved by retrying the lookup after `AlreadyRegistered`.
    pub fn createOrOpenTopic(self: *Participant, name: []const u8, config: topic_mod.CreateConfig) !*Topic {
        if (self.topics.items.len >= types.Limits.max_segments_per_participant) return error.TooManyTopics;
        if (self.registry_dir) |dir| {
            const registry = fs_registry.Registry.init(self.allocator, dir);
            try self.topics.ensureUnusedCapacity(self.allocator, 1);
            try self.registered.ensureUnusedCapacity(self.allocator, 1);
            const result = try registry.createOrOpen(name, config);
            self.topics.appendAssumeCapacity(result.topic);
            if (result.created) self.registered.appendAssumeCapacity(.{ .topic = result.topic });
            return result.topic;
        }
        const broker_path = self.broker_path orelse {
            var local = config;
            local.name = name;
            return self.createTopic(local);
        };
        try self.registered.ensureUnusedCapacity(self.allocator, 1);
        var session = broker_mod.Session.connect(broker_path) catch return error.InvalidPath;
        defer session.deinit();
        if (try session.openTopicBounded(self.allocator, name, config.qos, config.max_mapping_bytes)) |existing| {
            errdefer existing.deinit();
            try self.topics.append(self.allocator, existing);
            return existing;
        }

        var local = config;
        local.name = name;
        const created = try self.createTopic(local);
        session.registerTopic(created) catch |err| switch (err) {
            error.AlreadyRegistered => {
                self.destroyTopic(created);
                // Another participant won the creation race. Wait until its
                // broker registration becomes visible and attach it.
                var attempt: usize = 0;
                while (attempt < 100) : (attempt += 1) {
                    if (try session.openTopicBounded(self.allocator, name, config.qos, config.max_mapping_bytes)) |existing| {
                        errdefer existing.deinit();
                        try self.topics.append(self.allocator, existing);
                        return existing;
                    }
                    ipc.platform.sleepNanos(1_000_000);
                }
                return error.TopicNotFound;
            },
            else => {
                self.destroyTopic(created);
                return err;
            },
        };
        self.registered.appendAssumeCapacity(.{ .topic = created, .broker_path = broker_path });
        return created;
    }

    /// Refresh the broker TTL for every owned topic. Call periodically from
    /// the application event loop; the broker purges entries that stop
    /// heartbeating.
    pub fn heartbeat(self: *Participant) void {
        if (self.registry_dir != null) return; // pid liveness replaces TTL
        var active_path: ?[]const u8 = null;
        var session: ?broker_mod.Session = null;
        defer {
            if (session) |*open| open.deinit();
        }
        for (self.registered.items) |registration| {
            const broker_path = registration.broker_path orelse continue;
            if (active_path == null or !std.mem.eql(u8, active_path.?, broker_path)) {
                if (session) |*open| {
                    open.deinit();
                    session = null;
                }
                active_path = broker_path;
                session = broker_mod.Session.connect(broker_path) catch null;
            }
            if (session) |*open| _ = open.heartbeatTopic(registration.topic) catch false;
        }
    }

    /// Reclaim every owned topic whose creator process died. Returns the
    /// number of segments reset. Intended for a monitoring loop; a live owner
    /// is never touched.
    pub fn reapDeadTopics(self: *Participant) usize {
        var reaped: usize = 0;
        if (self.registry_dir) |dir| {
            const registry = fs_registry.Registry.init(self.allocator, dir);
            reaped += registry.reap();
        }
        for (self.topics.items) |topic| {
            if (topic.reclaimIfStale()) reaped += 1;
        }
        return reaped;
    }

    pub fn topicCount(self: *const Participant) usize {
        return self.topics.items.len;
    }

    pub fn findTopic(self: *const Participant, name: []const u8) ?*Topic {
        for (self.topics.items) |topic| {
            if (std.mem.eql(u8, topic.name(), name)) return topic;
        }
        return null;
    }

    /// Destroy one topic, unregister its discovery entry, and release its
    /// segment. The topic pointer must not have been used to create endpoints
    /// that outlive this call.
    pub fn destroyTopic(self: *Participant, topic: *Topic) void {
        var registration: ?Registration = null;
        for (self.registered.items, 0..) |candidate, index| {
            if (candidate.topic == topic) {
                registration = candidate;
                _ = self.registered.swapRemove(index);
                break;
            }
        }
        if (registration) |reg| {
            if (self.registry_dir) |dir| {
                const registry = fs_registry.Registry.init(self.allocator, dir);
                _ = registry.retire(topic.name(), topic.segmentId(), topic.header.generation);
            } else if (reg.broker_path) |path| {
                const client = broker_mod.Client.init(path);
                _ = client.unregisterTopic(topic) catch false;
            }
        }
        for (self.topics.items, 0..) |candidate, index| {
            if (candidate == topic) {
                _ = self.topics.swapRemove(index);
                topic.deinit();
                return;
            }
        }
    }
};

test "participant: creates, finds and destroys topics" {
    var participant = try Participant.init(std.testing.allocator, .{ .name = "test" });
    defer participant.deinit();

    const topic = try participant.createTopic(.{
        .name = "camera/front",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    try std.testing.expectEqual(@as(usize, 1), participant.topicCount());
    try std.testing.expect(participant.findTopic("camera/front") == topic);
    try std.testing.expect(participant.findTopic("missing") == null);
    try std.testing.expectError(error.InvalidName, participant.createTopic(.{ .name = "bad name" }));

    participant.destroyTopic(topic);
    try std.testing.expectEqual(@as(usize, 0), participant.topicCount());
}

test "participant: createOrOpenTopic shares a broker-registered topic" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-participant-{d}.sock", .{std.c.getpid()});

    const broker = try broker_mod.Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    {
        var first = try Participant.init(std.testing.allocator, .{ .name = "first", .broker_path = path });
        defer first.deinit();
        const created = try first.createOrOpenTopic("auto/fanout", .{
            .block_size = 128,
            .block_count = 16,
            .ring_capacity = 8,
            .spsc = true,
            .track_stats = true,
            .max_subscribers = 2,
            .subscriber_overflow = .drop_newest,
            .qos = .{ .history = .keep_all, .overflow = .block },
        });
        try std.testing.expect(created.fanout);

        var second = try Participant.init(std.testing.allocator, .{ .name = "second", .broker_path = path });
        defer second.deinit();
        const opened = try second.createOrOpenTopic("auto/fanout", .{
            .qos = .{ .history = .keep_all, .overflow = .block },
        });
        try std.testing.expectEqual(created.segmentId(), opened.segmentId());

        var subscriber = try opened.subscribe();
        defer subscriber.deinit();
        var publisher = created.publisher();
        try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publishSlice("dynamic"));
        var received = (try subscriber.take()) orelse return error.MissingSample;
        defer received.release();
        try std.testing.expectEqualStrings("dynamic", received.payload);

        first.heartbeat();
        second.heartbeat();
    }

    const client = broker_mod.Client.init(path);
    const entries = try client.list(std.testing.allocator);
    defer {
        for (entries) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 0), entries.len);
    try client.shutdown();
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "participant: registry_dir shares a topic without a broker" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-participant-fs-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);

    {
        var first = try Participant.init(std.testing.allocator, .{ .name = "first", .registry_dir = root });
        defer first.deinit();
        const created = try first.createOrOpenTopic("auto/fs", .{
            .block_size = 128,
            .block_count = 16,
            .ring_capacity = 8,
            .spsc = true,
            .track_stats = true,
            .max_subscribers = 2,
            .subscriber_overflow = .drop_newest,
            .qos = .{ .history = .keep_all, .overflow = .block },
        });

        var second = try Participant.init(std.testing.allocator, .{ .name = "second", .registry_dir = root });
        defer second.deinit();
        const opened = try second.createOrOpenTopic("auto/fs", .{
            .qos = .{ .history = .keep_all, .overflow = .block },
        });
        try std.testing.expectEqual(created.segmentId(), opened.segmentId());

        var subscriber = try opened.subscribe();
        defer subscriber.deinit();
        var publisher = created.publisher();
        try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publishSlice("fs"));
        var received = (try subscriber.take()) orelse return error.MissingSample;
        defer received.release();
        try std.testing.expectEqualStrings("fs", received.payload);
    }

    const registry = fs_registry.Registry.init(std.testing.allocator, root);
    try std.testing.expect((try registry.open("auto/fs")) == null);
}

test "participant: destroyTopic removes a filesystem-registry entry" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-participant-destroy-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);

    var participant = try Participant.init(std.testing.allocator, .{ .name = "destroy", .registry_dir = root });
    defer participant.deinit();
    const topic = try participant.createOrOpenTopic("destroy/topic", .{
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 4,
    });
    try std.testing.expectEqual(@as(usize, 1), participant.topicCount());

    const registry = fs_registry.Registry.init(std.testing.allocator, root);
    const opened = (try registry.open("destroy/topic")) orelse return error.MissingTopic;
    opened.deinit();

    participant.destroyTopic(topic);
    try std.testing.expectEqual(@as(usize, 0), participant.topicCount());
    try std.testing.expect((try registry.open("destroy/topic")) == null);
}
