//! A confirmed IPC subscription advertised through DDS endpoint properties.
const std = @import("std");
const ipc = @import("ipc");

pub const property_name = "ddsz.local_ipc.subscription.v1";
pub const publisher_property_name = "ddsz.local_ipc.publisher.v1";
pub const legacy_slot = std.math.maxInt(u32);

pub const Capability = struct {
    segment_id: u32,
    segment_generation: u64,
    slot_index: u32,
    slot_generation: u32,

    pub fn format(self: Capability, buffer: []u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "1:{d}:{d}:{d}:{d}", .{
            self.segment_id, self.segment_generation, self.slot_index, self.slot_generation,
        });
    }

    pub fn parse(value: []const u8) ?Capability {
        if (value.len > 96) return null;
        var parts = std.mem.splitScalar(u8, value, ':');
        if (!std.mem.eql(u8, parts.next() orelse return null, "1")) return null;
        const result = Capability{
            .segment_id = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null,
            .segment_generation = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null,
            .slot_index = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null,
            .slot_generation = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null,
        };
        if (parts.next() != null or result.segment_id == 0 or result.segment_generation == 0) return null;
        if (result.slot_index != legacy_slot and
            (result.slot_index >= ipc.abi.max_fanout_subscribers or result.slot_generation == 0)) return null;
        return result;
    }

    /// Registry identity and the live subscriber generation must both match.
    /// A locator on this host alone never establishes an IPC route.
    pub fn matches(self: Capability, topic: *ipc.shm.topic.Topic) bool {
        if (!self.matchesSegment(topic)) return false;
        if (self.slot_index == legacy_slot) return !topic.fanout and !topic.arena.recover_direct;
        if ((!topic.fanout and !topic.arena.recover_direct) or self.slot_index >= topic.max_subscribers) return false;
        const slot = &topic.segment.subscriberSlots()[self.slot_index];
        return slot.state.load(.acquire) == ipc.abi.subscriber_active and
            slot.generation.load(.acquire) == self.slot_generation;
    }

    pub fn matchesSegment(self: Capability, topic: *ipc.shm.topic.Topic) bool {
        return topic.segmentId() == self.segment_id and topic.header.generation == self.segment_generation;
    }
};

test "local IPC capability is bounded and rejects invalid identities" {
    const cap = Capability{ .segment_id = 17, .segment_generation = 2, .slot_index = 3, .slot_generation = 4 };
    var buffer: [96]u8 = undefined;
    try std.testing.expectEqualDeep(cap, Capability.parse(try cap.format(&buffer)).?);
    for ([_][]const u8{ "", "0:1:1:0:1", "1:0:1:0:1", "1:1:0:0:1", "1:1:1:16:1", "1:1:1:0:0", "1:1:1:0:1:extra" }) |value| {
        try std.testing.expect(Capability.parse(value) == null);
    }
}

test "local IPC capability stops matching a detached or reused slot" {
    var topic = try ipc.shm.topic.Topic.create(std.testing.allocator, .{
        .name = "capability-subscription",
        .block_size = 4096,
        .block_count = 4,
        .ring_capacity = 4,
        .max_subscribers = 2,
    });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    const cap = Capability{
        .segment_id = topic.segmentId(),
        .segment_generation = topic.header.generation,
        .slot_index = subscriber.slot_index,
        .slot_generation = subscriber.slot_generation,
    };
    try std.testing.expect(cap.matches(topic));
    var wrong = cap;
    wrong.segment_id +%= 1;
    try std.testing.expect(!wrong.matches(topic));
    subscriber.deinit();
    try std.testing.expect(!cap.matches(topic));
    var replacement = try topic.subscribe();
    defer replacement.deinit();
    try std.testing.expect(!cap.matches(topic));
}
