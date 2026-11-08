//! Participant owns the topics it creates and keeps their pointers stable for
//! publishers/subscribers. Cross-process attachment is explicit: a participant
//! can adopt a segment descriptor received through `ipc.control`.

const std = @import("std");
const types = @import("types.zig");
const qos_mod = @import("qos.zig");
const Topic = @import("../shm/topic.zig").Topic;
const topic_mod = @import("../shm/topic.zig");
const broker_mod = @import("../discovery/broker.zig");

pub const Options = struct {
    name: []const u8 = "commz",
    id: types.ParticipantId = 0,
};

pub const Error = error{
    InvalidName,
    TooManyTopics,
} || topic_mod.Error;

pub const Participant = struct {
    allocator: std.mem.Allocator,
    id: types.ParticipantId,
    name: []const u8,
    topics: std.ArrayList(*Topic) = .empty,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Participant {
        if (!types.validName(options.name, types.Limits.max_name_len)) return error.InvalidName;
        const id = if (options.id != 0) options.id else @as(u32, @truncate(@import("../platform.zig").epochNanos()));
        return .{
            .allocator = allocator,
            .id = id,
            .name = options.name,
        };
    }

    pub fn deinit(self: *Participant) void {
        for (self.topics.items) |topic| topic.deinit();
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
        _ = self;
        const client = broker_mod.Client.init(broker_path);
        try client.registerTopic(topic);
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

    /// Reclaim every owned topic whose creator process died. Returns the
    /// number of segments reset. Intended for a monitoring loop; a live owner
    /// is never touched.
    pub fn reapDeadTopics(self: *Participant) usize {
        var reaped: usize = 0;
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

    /// Destroy one topic and release its segment. The topic pointer must not
    /// have been used to create endpoints that outlive this call.
    pub fn destroyTopic(self: *Participant, topic: *Topic) void {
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
