//! Block and endpoint epochs must retire before a handle generation repeats.
const std = @import("std");
const abi = @import("../abi.zig");
const topic_mod = @import("topic.zig");
const Topic = topic_mod.Topic;
const gpa = std.testing.allocator;

fn canLoan(publisher: *topic_mod.Publisher) !bool {
    var loan = try publisher.loan();
    publisher.cancel(&loan);
    return true;
}

fn canSubscribe(topic: *Topic) !bool {
    var subscriber = try topic.subscribe();
    subscriber.deinit();
    return true;
}

test "generation exhaustion: direct final generation retains its view then retires" {
    const topic = try Topic.create(gpa, .{ .name = "generation/direct", .block_size = 4096, .block_count = 1, .ring_capacity = 2, .spsc = true, .qos = .{ .history = .keep_all, .overflow = .block } });
    defer topic.deinit();
    var publisher = topic.publisher();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    topic.arena.directBlock().generation.store(std.math.maxInt(u32) - 1, .release);
    var last = try publisher.loan();
    try std.testing.expectEqual(std.math.maxInt(u32), last.handle.generation);
    @memcpy(last.payload[0..4], "last");
    try last.setLength(4);
    _ = try publisher.publish(&last);
    var held = (try subscriber.take()).?;
    var retained = try held.retain();
    held.release();
    try std.testing.expectError(error.Exhausted, canLoan(&publisher));
    try std.testing.expectEqualStrings("last", retained.payload);
    retained.release();
    try std.testing.expectError(error.GenerationExhausted, canLoan(&publisher));
    try std.testing.expect(topic.header.flags & abi.Flags.stale != 0);
    subscriber.deinit();
    const original = topic.header.generation;
    try std.testing.expectError(error.GenerationExhausted, topic.reclaim(true));
    try std.testing.expectEqual(original, topic.header.generation);
}

test "generation exhaustion: direct subscription cannot reuse a maximum epoch" {
    const topic = try Topic.create(gpa, .{ .name = "generation/direct-slot", .block_size = 4096, .block_count = 1, .ring_capacity = 2, .spsc = true, .qos = .{ .history = .keep_all, .overflow = .block } });
    defer topic.deinit();
    const slot = &topic.segment.subscriberSlots()[0];
    slot.generation.store(std.math.maxInt(u32) - 1, .release);
    var last = try topic.subscribe();
    try std.testing.expectEqual(std.math.maxInt(u32), last.direct_token.?.actor.generation);
    last.deinit();
    try std.testing.expectError(error.GenerationExhausted, canSubscribe(topic));
    try std.testing.expectEqual(std.math.maxInt(u32), slot.generation.load(.acquire));
    try std.testing.expect(topic.header.flags & abi.Flags.stale != 0);
}

test "generation exhaustion: final fanout references retire without invalidating a live view" {
    const topic = try Topic.create(gpa, .{ .name = "generation/fanout", .block_size = 256, .block_count = 4, .ring_capacity = 4, .max_subscribers = 2, .qos = .{ .history = .keep_all, .overflow = .block } });
    defer topic.deinit();
    var publisher = topic.publisher();
    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();
    const block = try topic.arena.blockAtIndex(0);
    block.generation.store(std.math.maxInt(u32), .release);
    var last = try publisher.loan();
    try std.testing.expectEqual(std.math.maxInt(u32), last.handle.generation);
    const handle = last.handle;
    @memcpy(last.payload[0..4], "last");
    try last.setLength(4);
    _ = try publisher.publish(&last);
    var held = (try first.take()).?;
    var retained = try held.retain();
    defer retained.release();
    held.release();
    var other = (try second.take()).?;
    other.release();
    try std.testing.expectEqualStrings("last", retained.payload);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u32)), block.generation.load(.acquire));
    retained.release();
    try std.testing.expect(topic.header.flags & abi.Flags.stale != 0);
    try std.testing.expectError(error.StaleHandle, topic.arena.validate(handle));
    try std.testing.expectError(error.GenerationExhausted, canLoan(&publisher));
    const marker = block.generation.load(.acquire);
    _ = topic.reapDeadSubscribers();
    try std.testing.expectEqual(marker, block.generation.load(.acquire));
}

test "generation exhaustion: force reset preserves monotonic flat block generations" {
    for ([_]bool{ true, false }) |spsc| {
        const topic = try Topic.create(gpa, .{ .name = "generation/flat-reset", .block_size = 256, .block_count = 4, .ring_capacity = 4, .spsc = spsc, .qos = .{ .history = .keep_all, .overflow = .block } });
        defer topic.deinit();
        try std.testing.expect(topic.arena.flat);
        topic.header.generation = 1;
        var publisher = topic.publisher();
        var loans: [4]topic_mod.Loan = undefined;
        try std.testing.expectEqual(@as(usize, 4), publisher.loanBatch(&loans));
        // Old reset rebased every block on segment generation + 1, and its
        // segment increment made the deterministic collision equal to three.
        const stale = abi.MessageHandle{ .segment_id = topic.segmentId(), .generation = 3, .offset = loans[0].handle.offset, .length = 0 };
        for (&loans) |*loan| publisher.cancel(loan);
        const index = (stale.offset - topic.arena.data_offset) / topic.arena.block_size;
        if (spsc) topic.arena.generations[index] = 9 else (try topic.arena.blockAtIndex(index)).generation.store(9, .release);
        try topic.reclaim(true);
        try std.testing.expectError(error.StaleHandle, topic.arena.validate(stale));
        const current = if (spsc) topic.arena.generations[index] else (try topic.arena.blockAtIndex(index)).generation.load(.acquire);
        try std.testing.expectEqual(@as(u64, 10), current);
    }
}
