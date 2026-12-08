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

test "generation exhaustion: direct producer and fanout subscriber epochs cannot wrap" {
    const direct = try Topic.create(gpa, .{ .name = "generation/producer", .block_size = 4096, .block_count = 1, .ring_capacity = 2, .spsc = true, .qos = .{ .history = .keep_all, .overflow = .block } });
    defer direct.deinit();
    var publisher = direct.publisher();
    var warmed = try publisher.loan();
    publisher.cancel(&warmed);
    const row = &direct.segment.processSlots()[publisher.topic.arena.direct_actor.?.index];
    row.generation.store(std.math.maxInt(u32), .release);
    row.identity.store(0, .release);
    try std.testing.expectError(error.GenerationExhausted, canLoan(&publisher));
    try std.testing.expectEqual(std.math.maxInt(u32), row.generation.load(.acquire));

    for ([_]bool{ true, false }) |recoverable| {
        const fanout = try Topic.create(gpa, .{ .name = "generation/subscriber", .block_size = 256, .block_count = 4, .ring_capacity = 4, .max_subscribers = 2, .recover_borrowers = recoverable });
        defer fanout.deinit();
        const slot = &fanout.segment.subscriberSlots()[0];
        slot.generation.store(std.math.maxInt(u32) - 1, .release);
        var last = try fanout.subscribe();
        try std.testing.expectEqual(std.math.maxInt(u32), last.slot_generation);
        last.deinit();
        try std.testing.expectEqual(std.math.maxInt(u32), slot.generation.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), fanout.header.subscriber_count.load(.acquire));
        try std.testing.expectError(error.GenerationExhausted, canSubscribe(fanout));
        try std.testing.expectEqual(@as(usize, 0), fanout.reapDeadSubscribers());
    }
}

test "generation exhaustion: flat scalar and batch returns do not requeue terminal blocks" {
    for ([_]bool{ true, false }) |spsc| for ([_]bool{ true, false }) |received_batch| for ([_]bool{ true, false }) |trusted_local| {
        const topic = try Topic.create(gpa, .{ .name = "generation/flat-return", .block_size = 256, .block_count = 4, .ring_capacity = 4, .spsc = spsc, .trusted_local = trusted_local, .qos = .{ .history = .keep_all, .overflow = .block } });
        defer topic.deinit();
        var publisher = topic.publisher();
        var subscriber = try topic.subscribe();
        defer subscriber.deinit();
        var loans: [4]topic_mod.Loan = undefined;
        try std.testing.expectEqual(@as(usize, 4), publisher.loanBatch(&loans));
        const index = (loans[0].handle.offset - topic.arena.data_offset) / topic.arena.block_size;
        loans[0].handle.generation = std.math.maxInt(u32);
        if (spsc) topic.arena.generations[index] = std.math.maxInt(u32) else loans[0].block.?.generation.store(std.math.maxInt(u32), .release);
        const terminal = loans[0].handle;
        if (received_batch) {
            for (&loans) |*loan| {
                @memcpy(loan.payload[0..4], "last");
                try loan.setLength(4);
            }
            try std.testing.expectEqual(@as(usize, 4), try publisher.publishBatchTrusted(&loans));
            var samples: [4]topic_mod.Received = undefined;
            try std.testing.expectEqual(@as(usize, 4), try subscriber.takeBatch(&samples));
            topic_mod.Received.releaseBatch(&samples);
        } else {
            const handles = [_]abi.MessageHandle{ loans[0].handle, loans[1].handle, loans[2].handle, loans[3].handle };
            try std.testing.expectEqual(@as(usize, 4), topic.arena.releaseBatch(&handles));
        }
        try std.testing.expectError(error.StaleHandle, topic.arena.validate(terminal));
        var old = terminal;
        old.generation = 0;
        try std.testing.expectError(error.StaleHandle, topic.arena.validate(old));
        try std.testing.expectError(error.GenerationExhausted, canLoan(&publisher));
        try std.testing.expectEqual(@as(u64, 3), topic.header.free_count.load(.acquire));
    };
}

test "generation exhaustion: reset rejects terminal input before changing any block or header" {
    for ([_]bool{ true, false }) |spsc| {
        const topic = try Topic.create(gpa, .{ .name = "generation/preflight", .block_size = 256, .block_count = 4, .ring_capacity = 4, .spsc = spsc, .qos = .{ .history = .keep_all, .overflow = .block } });
        defer topic.deinit();
        if (spsc) {
            topic.arena.generations[0] = 8;
            topic.arena.generations[3] = std.math.maxInt(u32);
        } else {
            (try topic.arena.blockAtIndex(0)).generation.store(8, .release);
            (try topic.arena.blockAtIndex(3)).generation.store(std.math.maxInt(u32), .release);
        }
        const original = topic.header.generation;
        const head = topic.header.free_head.load(.acquire);
        try std.testing.expectError(error.GenerationExhausted, topic.reclaim(true));
        try std.testing.expectEqual(original, topic.header.generation);
        try std.testing.expectEqual(head, topic.header.free_head.load(.acquire));
        const first = if (spsc) topic.arena.generations[0] else (try topic.arena.blockAtIndex(0)).generation.load(.acquire);
        try std.testing.expectEqual(@as(u64, 8), first);
    }
    const fanout = try Topic.create(gpa, .{ .name = "generation/live-loan", .block_size = 256, .block_count = 4, .ring_capacity = 4, .max_subscribers = 2 });
    defer fanout.deinit();
    var publisher = fanout.publisher();
    var held = try publisher.loan();
    defer publisher.cancel(&held);
    @memcpy(held.payload[0..4], "held");
    try std.testing.expectError(error.BorrowersAlive, fanout.reclaim(true));
    try std.testing.expectEqualStrings("held", held.payload[0..4]);
}

test "generation exhaustion: a crashed direct producer at the terminal generation is not recycled" {
    const topic = try Topic.create(gpa, .{ .name = "generation/crashed-direct", .block_size = 4096, .block_count = 1, .ring_capacity = 2, .spsc = true, .qos = .{ .history = .keep_all, .overflow = .block } });
    defer topic.deinit();
    topic.arena.directBlock().generation.store(std.math.maxInt(u32) - 1, .release);
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        const fd = std.c.dup(topic.segmentFd());
        if (fd < 0) std.c._exit(10);
        const attached = Topic.attach(gpa, fd, topic.qos) catch std.c._exit(11);
        var publisher = attached.publisher();
        const loan = publisher.loan() catch std.c._exit(12);
        if (loan.handle.generation != std.math.maxInt(u32)) std.c._exit(13);
        std.c._exit(0);
    }
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status);
    try std.testing.expectEqual(@as(usize, 1), topic.reapDeadSubscribers());
    var publisher = topic.publisher();
    try std.testing.expectError(error.GenerationExhausted, canLoan(&publisher));
    try std.testing.expect(topic.header.flags & abi.Flags.stale != 0);
}

test "generation exhaustion: ring reset preserves queued data at the maximum segment epoch" {
    const topic = try Topic.create(gpa, .{ .name = "generation/ring-reset", .block_size = 256, .block_count = 4, .ring_capacity = 4 });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("stay");
    topic.header.generation = std.math.maxInt(u64);
    const head = topic.ring.head.load(.acquire);
    const tail = topic.ring.tail.load(.acquire);
    topic.ring.reset();
    try std.testing.expectEqual(std.math.maxInt(u64), topic.header.generation);
    try std.testing.expectEqual(head, topic.ring.head.load(.acquire));
    try std.testing.expectEqual(tail, topic.ring.tail.load(.acquire));
    try std.testing.expectError(error.GenerationExhausted, canLoan(&publisher));
    var sample = (try subscriber.take()) orelse return error.MissingQueuedData;
    defer sample.release();
    try std.testing.expectEqualStrings("stay", sample.payload);
}
