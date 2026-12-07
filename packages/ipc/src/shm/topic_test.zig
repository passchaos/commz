//! Topic data-plane tests. Kept separate from `topic.zig` so the implementation
//! file stays navigable; the test blocks use only the public Topic API.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const qos_mod = @import("../core/qos.zig");
const topic_mod = @import("topic.zig");
const Topic = topic_mod.Topic;
const Publisher = topic_mod.Publisher;
const Subscriber = topic_mod.Subscriber;
const Loan = topic_mod.Loan;
const Received = topic_mod.Received;
const PublishResult = topic_mod.PublishResult;

test "topic: local eventfd is exposed and published samples are visible" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-eventfd",
        .block_size = 1024,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    try std.testing.expect(topic.wakeFd() != null);
    var publisher = topic.publisher();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("wake"));

    var subscriber = topic.subscriber();
    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings("wake", received.payload);
}

test "topic: takeBlocking wakes a blocked subscriber through eventfd" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-eventfd-block",
        .block_size = 1024,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var subscriber = topic.subscriber();
    const PublisherThread = struct {
        fn run(target: *Topic) void {
            platform.sleepNanos(2_000_000);
            var publisher = target.publisher();
            _ = publisher.publishSlice("late") catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, PublisherThread.run, .{topic});
    defer thread.join();

    var received = (try subscriber.takeBlocking(1_000_000_000)) orelse return error.TestUnexpectedResult;
    defer received.release();
    try std.testing.expectEqualStrings("late", received.payload);
}

test "topic: loanBatch and publishBatch round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-batch-publish",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loans: [4]Loan = undefined;
    const count = publisher.loanBatch(&loans);
    try std.testing.expectEqual(@as(usize, 4), count);
    for (loans[0..count]) |*pending| {
        try pending.setLength(1);
    }

    const pushed = try publisher.publishBatch(loans[0..count]);
    try std.testing.expectEqual(@as(usize, 4), pushed);

    var batch: [4]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), taken);
    Received.releaseBatch(batch[0..taken]);
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
}

test "topic: publishBatchTrusted round trip on a flat no-stats topic" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-trusted-batch",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    // The trusted path only engages when the allocator is flat, statistics
    // are disabled and the topic is not a single-block direct topic.
    try std.testing.expect(topic.arena.flat);
    try std.testing.expect(topic.compact_ring);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loans: [5]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 5);
    try std.testing.expectEqual(@as(usize, 5), count);
    for (loans[0..count], 0..) |*loan, index| {
        @memset(loan.payload[0..5], 'a' + @as(u8, @intCast(index)));
    }

    try std.testing.expectEqual(@as(usize, 5), try publisher.publishBatchTrusted(loans[0..count]));

    var batch: [5]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 5), taken);
    for (batch[0..taken], 0..) |received, index| {
        const expected: u8 = 'a' + @as(u8, @intCast(index));
        try std.testing.expectEqual(@as(usize, 5), received.payload.len);
        for (received.payload) |byte| try std.testing.expectEqual(expected, byte);
    }
    Received.releaseBatch(batch[0..taken]);

    // Released blocks must return to the flat free list and be reusable.
    var reused: [5]Loan = undefined;
    const reused_count = try publisher.loanBatchSized(&reused, 1);
    try std.testing.expectEqual(@as(usize, 5), reused_count);
    try std.testing.expectEqual(@as(usize, 5), try publisher.publishBatchTrusted(reused[0..reused_count]));

    const drained = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 5), drained);
    for (batch[0..drained]) |received| {
        try std.testing.expectEqual(@as(usize, 1), received.payload.len);
    }
    Received.releaseBatch(batch[0..drained]);
}

test "topic: takeBatch and releaseBatch round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-batch",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("batch"));
    }

    var batch: [4]Received = undefined;
    const count = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), count);
    Received.releaseBatch(batch[0..count]);
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
}

test "topic: multi-KiB block batch uses the prefetch path" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-prefetch",
        .block_size = 4096,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        // Transient-local keeps the intrusive free list (non-flat), which is
        // the configuration that still needs block-header prefetching.
        .qos = .{ .history = .keep_all, .overflow = .block, .durability = .transient_local },
    });
    defer topic.deinit();
    try std.testing.expect(topic.prefetch_block_headers);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loans: [6]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 8);
    try std.testing.expectEqual(@as(usize, 6), count);
    for (loans[0..count]) |*loan| {
        @memcpy(loan.payload[0..8], "prefetch");
    }
    try std.testing.expectEqual(@as(usize, 6), try publisher.publishBatch(loans[0..count]));

    var batch: [6]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 6), taken);
    defer Received.releaseBatch(batch[0..taken]);
    for (batch[0..taken]) |received| {
        try std.testing.expectEqualStrings("prefetch", received.payload);
    }
}

test "topic: prefetch path ignores out-of-range offsets" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-prefetch-bounds",
        .block_size = 4096,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        // A deadline disables the compact ring so the test can inject forged
        // entries through the sequence-word writer below; transient-local
        // keeps the topic non-flat so it uses the prefetch path.
        .qos = .{
            .history = .keep_all,
            .overflow = .block,
            .deadline_ns = 1_000_000_000,
            .durability = .transient_local,
        },
    });
    defer topic.deinit();
    try std.testing.expect(topic.prefetch_block_headers);
    try std.testing.expect(!topic.compact_ring);

    var subscriber = topic.subscriber();
    var index: usize = 0;
    while (index < 5) : (index += 1) {
        const forged = abi.MessageHandle{
            .segment_id = topic.segmentId(),
            .generation = 1,
            .offset = topic.segment.memory.len + index * 4096,
            .length = 8,
        };
        try topic.ring.tryPush(&.{ .handle = forged, .kind = .data, .flags = 0, .timestamp_ns = 0 });
    }

    var batch: [8]Received = undefined;
    try std.testing.expectError(error.InvalidOffset, subscriber.takeBatch(&batch));
}

test "topic: inline small payload round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 4,
        .spsc = true,
        .inline_max_bytes = 32,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(@as(u16, 32), topic.inline_max_bytes);
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("hello inline"));

    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqual(abi.MessageKind.inline_payload, received.kind);
    try std.testing.expectEqualStrings("hello inline", received.payload);
}

test "topic: inline batch publish and take round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline-batch",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 128,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var buffers: [100][8]u8 = undefined;
    var slices: [100][]const u8 = undefined;
    for (&slices, 0..) |*slice, index| {
        slice.* = std.fmt.bufPrint(&buffers[index], "m{d}", .{index}) catch unreachable;
    }

    var published: usize = 0;
    while (published < slices.len) {
        const pushed = try publisher.publishSliceBatch(slices[published..]);
        try std.testing.expect(pushed > 0);
        published += pushed;
    }
    try std.testing.expectEqual(@as(usize, slices.len), published);

    var batch: [32]Received = undefined;
    var taken_total: usize = 0;
    while (taken_total < slices.len) {
        const taken = try subscriber.takeBatch(&batch);
        try std.testing.expect(taken > 0);
        for (batch[0..taken], 0..) |received, index| {
            try std.testing.expectEqual(abi.MessageKind.inline_payload, received.kind);
            try std.testing.expectEqualStrings(slices[taken_total + index], received.payload);
        }
        Received.releaseBatch(batch[0..taken]);
        taken_total += taken;
    }
    try std.testing.expectEqual(@as(usize, slices.len), taken_total);
}

test "topic: inline batch keeps per-sample payload buffers" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline-batch-buffers",
        .block_size = 256,
        .block_count = 4,
        .ring_capacity = 8,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    const payloads = [_][]const u8{ "m0", "m1", "m2", "m3" };
    try std.testing.expectEqual(@as(usize, 4), try publisher.publishSliceBatch(&payloads));

    var batch: [4]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), taken);
    try std.testing.expectEqualStrings("m0", batch[0].payload);
    try std.testing.expectEqualStrings("m1", batch[1].payload);
    try std.testing.expectEqualStrings("m2", batch[2].payload);
    try std.testing.expectEqualStrings("m3", batch[3].payload);
    try std.testing.expect(batch[0].payload.ptr != batch[1].payload.ptr);
    try std.testing.expect(batch[1].payload.ptr != batch[2].payload.ptr);
}

test "topic: inline batch stops at an oversized payload" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline-batch-limit",
        .block_size = 256,
        .block_count = 4,
        .ring_capacity = 8,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    const payloads = [_][]const u8{ "tiny", "this-is-too-long" };
    try std.testing.expectEqual(@as(usize, 1), try publisher.publishSliceBatch(&payloads));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("this-is-too-long"));

    var first = (try subscriber.take()).?;
    defer first.release();
    try std.testing.expectEqual(abi.MessageKind.inline_payload, first.kind);
    try std.testing.expectEqualStrings("tiny", first.payload);

    var second = (try subscriber.take()).?;
    defer second.release();
    try std.testing.expectEqual(abi.MessageKind.data, second.kind);
    try std.testing.expectEqualStrings("this-is-too-long", second.payload);
}

test "topic: block batch publish after inline reuses ring slots safely" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-inline-then-block",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    // Fill every ring slot with an inline sample, then drain them so the slots
    // are reused by the following block batch.
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("inline"));
        var received = (try subscriber.take()).?;
        defer received.release();
        try std.testing.expectEqual(abi.MessageKind.inline_payload, received.kind);
        try std.testing.expectEqualStrings("inline", received.payload);
    }

    var loans: [4]Loan = undefined;
    const count = publisher.loanBatch(&loans);
    try std.testing.expectEqual(@as(usize, 4), count);
    for (loans[0..count]) |*pending| {
        @memcpy(pending.payload[0..6], "block!");
        try pending.setLength(6);
    }
    try std.testing.expectEqual(@as(usize, 4), try publisher.publishBatch(loans[0..count]));

    var batch: [4]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), taken);
    defer Received.releaseBatch(batch[0..taken]);
    for (batch[0..taken]) |received| {
        try std.testing.expectEqual(abi.MessageKind.data, received.kind);
        try std.testing.expectEqualStrings("block!", received.payload);
    }
}

test "topic: spsc single-block round trip without stats" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-spsc",
        .block_size = 1024,
        .block_count = 1,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = false,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("spsc"));

    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings("spsc", received.payload);
    try std.testing.expectEqual(@as(u64, 0), topic.stats().published_total);
}

test "topic: loan/publish/take/release keeps payload bytes zero-copy" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-roundtrip",
        .block_size = 1024,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loan = try publisher.loan();
    const bytes = "hello commz";
    @memcpy(loan.payload[0..bytes.len], bytes);
    try loan.setLength(bytes.len);
    try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));

    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings(bytes, received.payload);
    try std.testing.expectEqual(abi.MessageKind.data, received.kind);

    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
}

test "topic: drop_newest frees the rejected loan and counts the drop" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-drop-newest",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 2,
        .qos = .{ .overflow = .drop_newest },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("a"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("b"));
    try std.testing.expectEqual(PublishResult.dropped_newest, try publisher.publishSlice("c"));
    try std.testing.expectEqual(@as(u64, 1), topic.stats().dropped_total);
    try std.testing.expectEqual(@as(u64, 2), topic.stats().queued);
}

test "topic: drop_oldest evicts the oldest sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-drop-oldest",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 2,
        .qos = .{ .overflow = .drop_oldest },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("old"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("mid"));
    try std.testing.expectEqual(PublishResult.dropped_oldest, try publisher.publishSlice("new"));
    try std.testing.expectEqual(@as(u64, 1), topic.stats().dropped_total);

    var first = (try subscriber.take()).?;
    defer first.release();
    try std.testing.expectEqualStrings("mid", first.payload);
    var second = (try subscriber.take()).?;
    defer second.release();
    try std.testing.expectEqualStrings("new", second.payload);
}

test "topic: block policy leaves the loan retryable" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-block",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 2,
        .qos = .{ .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("a"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("b"));
    try std.testing.expectEqual(PublishResult.would_block, try publisher.publishSlice("c"));

    var received = (try subscriber.take()).?;
    received.release();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("d"));
}

test "topic: forged ring entry is rejected without touching the payload" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-forged",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var subscriber = topic.subscriber();
    const forged = abi.MessageHandle{
        .segment_id = topic.segmentId(),
        .generation = 1,
        .offset = topic.header.data_offset,
        .length = 8,
    };
    try topic.ring.tryPush(&.{ .handle = forged, .kind = .data, .flags = 0, .timestamp_ns = 0 });
    try std.testing.expectError(error.StaleHandle, subscriber.take());
}

test "topic: takeBlocking returns immediately when data is queued" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-blocking",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("ready"));

    var received = (try subscriber.takeBlocking(10_000_000)).?;
    defer received.release();
    try std.testing.expectEqualStrings("ready", received.payload);
}

test "topic: takeBlocking times out on an empty queue" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-timeout",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var subscriber = topic.subscriber();
    const start = platform.epochNanos();
    try std.testing.expectEqual(@as(?Received, null), try subscriber.takeBlocking(2_000_000));
    try std.testing.expect(platform.epochNanos() - start >= 1_000_000);
}

test "topic: keep_last history depth bounds the queue" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-depth",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 8,
        .qos = .{ .history = .keep_last, .depth = 2, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("a"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("b"));
    try std.testing.expectEqual(PublishResult.dropped_oldest, try publisher.publishSlice("c"));
    try std.testing.expectEqual(@as(u64, 2), topic.stats().queued);
    try std.testing.expectEqual(@as(u64, 1), topic.stats().dropped_total);

    var first = (try subscriber.take()).?;
    defer first.release();
    try std.testing.expectEqualStrings("b", first.payload);
    var second = (try subscriber.take()).?;
    defer second.release();
    try std.testing.expectEqualStrings("c", second.payload);
}

test "topic: best_effort degrades block to drop_newest" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-best-effort",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 2,
        .qos = .{ .reliability = .best_effort, .overflow = .block, .history = .keep_all },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("a"));
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("b"));
    try std.testing.expectEqual(PublishResult.dropped_newest, try publisher.publishSlice("c"));
}

test "topic: lifespan expiry drops the sample on take" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-lifespan",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .qos = .{ .lifespan_ns = 1_000 },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("old"));
    platform.sleepNanos(2_000_000);

    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());
    try std.testing.expectEqual(@as(u64, 1), topic.stats().dropped_total);
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
}

test "topic: transient_local latch survives queue release and updates" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-transient",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .qos = .{ .durability = .transient_local, .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("first"));
    var queued = (try subscriber.take()).?;
    queued.release();

    var new_subscriber = topic.subscriber();
    var latched = (try new_subscriber.takeLatched()).?;
    try std.testing.expectEqualStrings("first", latched.payload);
    latched.release();

    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("second"));
    var queued_second = (try subscriber.take()).?;
    queued_second.release();
    var latched_second = (try new_subscriber.takeLatched()).?;
    try std.testing.expectEqualStrings("second", latched_second.payload);
    latched_second.release();

    topic.clearLatch();
    try std.testing.expectEqual(@as(u64, 0), topic.stats().outstanding_blocks);
    try std.testing.expectEqual(topic.stats().block_count, topic.stats().free_blocks);
}

test "topic: volatile topics expose no latched sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-volatile",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    _ = try publisher.publishSlice("x");
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(@as(?Received, null), try subscriber.takeLatched());
}

test "topic: heartbeat liveliness and deadline reporting" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-liveness",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .qos = .{ .deadline_ns = 1_000_000, .liveliness_lease_ns = 1_000_000 },
    });
    defer topic.deinit();

    topic.heartbeat();
    try std.testing.expect(topic.livelinessAlive(10_000_000));
    try std.testing.expect(!topic.livelinessExpired());
    platform.sleepNanos(2_000_000);
    try std.testing.expect(!topic.livelinessAlive(1_000_000));
    try std.testing.expect(topic.livelinessExpired());

    // Automatic liveliness is refreshed by publish, without an explicit
    // heartbeat.
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("x");
    const published_at = platform.epochNanos();
    try std.testing.expect(topic.livelinessAlive(1_000_000));
    try std.testing.expect(!topic.livelinessExpired());
    try std.testing.expect(!topic.deadlineMissed(published_at));
    platform.sleepNanos(2_000_000);
    try std.testing.expect(topic.deadlineMissed(platform.epochNanos()));
    try std.testing.expect(topic.livelinessExpired());
}

test "topic: deadline QoS rejects an empty wait" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-deadline",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .qos = .{ .deadline_ns = 1_000_000 },
    });
    defer topic.deinit();

    var subscriber = topic.subscriber();
    try std.testing.expectError(error.DeadlineMissed, subscriber.takeDeadline());
    var publisher = topic.publisher();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("on-time"));
    var received = (try subscriber.takeDeadline()).?;
    defer received.release();
    try std.testing.expectEqualStrings("on-time", received.payload);
}

test "topic: mpmc batch stress preserves every message" {
    const Stress = struct {
        const Ctx = struct {
            topic: *Topic,
            producers: usize,
            consumers: usize,
            total: usize,
            per_producer: usize,
            ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            ready_target: u32,
            go: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            consumed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            producers_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            sequences: [4]std.ArrayList(u64) = .{ .empty, .empty, .empty, .empty },
            allocator: std.mem.Allocator,
        };

        fn waitForGo(ctx: *Ctx) void {
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < ctx.ready_target) std.atomic.spinLoopHint();
            while (!ctx.go.load(.acquire)) std.atomic.spinLoopHint();
        }

        fn producer(ctx: *Ctx, index: usize) void {
            var publisher = ctx.topic.publisher();
            var loans: [16]Loan = undefined;
            waitForGo(ctx);

            const start_index = index * ctx.per_producer;
            const end_index = start_index + ctx.per_producer;
            var sequence = start_index;
            while (sequence < end_index) {
                const want = @min(loans.len, end_index - sequence);
                const count = publisher.loanBatch(loans[0..want]);
                if (count == 0) {
                    std.Thread.yield() catch {};
                    continue;
                }
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    var value = sequence + i;
                    loans[i].setLength(8) catch @panic("stress setLength failed");
                    @memcpy(loans[i].payload[0..8], std.mem.asBytes(&value));
                }
                const pushed = publisher.publishBatch(loans[0..count]) catch @panic("stress publishBatch failed");
                sequence += pushed;
                if (pushed < count) {
                    for (loans[pushed..count]) |*loan| publisher.cancel(loan);
                }
            }
            _ = ctx.producers_done.fetchAdd(1, .acq_rel);
        }

        fn consumer(ctx: *Ctx, index: usize) void {
            var subscriber = ctx.topic.subscriber();
            var batch: [32]Received = undefined;
            waitForGo(ctx);

            const start = platform.monotonicNanos();
            while (true) {
                if (ctx.consumed.load(.acquire) >= ctx.total) break;
                const count = subscriber.takeBatch(&batch) catch @panic("stress takeBatch failed");
                if (count > 0) {
                    var i: usize = 0;
                    while (i < count) : (i += 1) {
                        const sequence = std.mem.bytesToValue(u64, batch[i].payload[0..8]);
                        ctx.sequences[index].append(ctx.allocator, sequence) catch @panic("stress append failed");
                    }
                    Received.releaseBatch(batch[0..count]);
                    _ = ctx.consumed.fetchAdd(count, .acq_rel);
                } else {
                    if (ctx.producers_done.load(.acquire) == ctx.producers and
                        ctx.consumed.load(.acquire) >= ctx.total) break;
                    if (platform.monotonicNanos() - start > 10_000_000_000) {
                        @panic("mpmc stress timeout");
                    }
                    std.Thread.yield() catch {};
                }
            }
        }
    };

    const producers: usize = 4;
    const consumers: usize = 4;
    const per_producer: usize = 5_000;
    const total = producers * per_producer;
    const allocator = std.heap.page_allocator;

    var topic = try Topic.create(allocator, .{
        .name = "topic-mpmc-stress",
        .block_size = 128,
        .block_count = 256,
        .ring_capacity = 256,
        .spsc = false,
        .track_stats = false,
        .inline_max_bytes = 0,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var ctx = Stress.Ctx{
        .topic = topic,
        .producers = producers,
        .consumers = consumers,
        .total = total,
        .per_producer = per_producer,
        .ready_target = @intCast(producers + consumers),
        .allocator = allocator,
    };
    defer {
        for (&ctx.sequences) |*list| list.deinit(allocator);
    }

    var threads: [8]std.Thread = undefined;
    var thread_count: usize = 0;
    var index: usize = 0;
    while (index < producers) : (index += 1) {
        threads[thread_count] = try std.Thread.spawn(.{}, Stress.producer, .{ &ctx, index });
        thread_count += 1;
    }
    index = 0;
    while (index < consumers) : (index += 1) {
        threads[thread_count] = try std.Thread.spawn(.{}, Stress.consumer, .{ &ctx, index });
        thread_count += 1;
    }

    while (ctx.ready.load(.acquire) < ctx.ready_target) std.atomic.spinLoopHint();
    ctx.go.store(true, .release);
    for (threads[0..thread_count]) |thread| thread.join();

    var all: std.ArrayList(u64) = .empty;
    defer all.deinit(allocator);
    for (&ctx.sequences) |*list| {
        try all.appendSlice(allocator, list.items);
    }
    try std.testing.expectEqual(total, all.items.len);
    std.mem.sort(u64, all.items, {}, std.sort.asc(u64));
    for (all.items, 0..) |value, expected| {
        try std.testing.expectEqual(@as(u64, @intCast(expected)), value);
    }
}

test "topic: takeBlocking is woken by a publish from another thread" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-wakeup",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    const Producer = struct {
        fn run(target: *Topic) void {
            platform.sleepNanos(2_000_000);
            var publisher = target.publisher();
            _ = publisher.publishSlice("wake") catch {};
        }
    };
    const producer = try std.Thread.spawn(.{}, Producer.run, .{topic});
    defer producer.join();

    var subscriber = topic.subscriber();
    const start = platform.epochNanos();
    var received = (try subscriber.takeBlocking(1_000_000_000)) orelse return error.MissingSample;
    defer received.release();
    try std.testing.expectEqualStrings("wake", received.payload);
    try std.testing.expect(platform.epochNanos() - start >= 1_000_000);
}

test "topic: macOS cross-process publish wakes takeBlocking" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-wakeup-process",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();
    // Cross-process waiters use the shared wake word instead of the local
    // eventfd; this is also what enables the Darwin ulock path.
    topic.markShared();

    var subscriber = topic.subscriber();
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        platform.sleepNanos(50 * std.time.ns_per_ms);
        var publisher = topic.publisher();
        const result = publisher.publishSlice("wake") catch std.c._exit(1);
        if (result != .published) std.c._exit(2);
        std.c._exit(0);
    }

    const start = platform.epochNanos();
    var received = (try subscriber.takeBlocking(1_000_000_000)) orelse return error.MissingSample;
    defer received.release();
    const elapsed = platform.epochNanos() - start;
    try std.testing.expectEqualStrings("wake", received.payload);
    // A sleep-poll fallback would need up to the full timeout; the ulock
    // wakeup should arrive close to the child's 50 ms publish delay.
    try std.testing.expect(elapsed < 500 * std.time.ns_per_ms);

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "topic: direct single-block handoff round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .inline_max_bytes = 32,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.direct);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    // Inline storage is ignored on direct topics; the block path is used.
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("hello direct"));
    var received = (try subscriber.take()).?;
    try std.testing.expectEqual(abi.MessageKind.data, received.kind);
    try std.testing.expectEqualStrings("hello direct", received.payload);

    // A sample that has been taken but not released is not handed out twice.
    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());
    try std.testing.expectError(error.Exhausted, publisher.loan());

    received.release();
    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());

    // The block is reusable after release, with a new generation.
    var loan = try publisher.loan();
    @memcpy(loan.payload[0..3], "abc");
    try loan.setLength(3);
    try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    var second = (try subscriber.take()).?;
    defer second.release();
    try std.testing.expectEqualStrings("abc", second.payload);
    try std.testing.expect(second.handle.generation != received.handle.generation);
}

test "topic: direct cancel invalidates the loan handle" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-cancel",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loan = try publisher.loan();
    const cancelled = loan.handle;
    publisher.cancel(&loan);

    // The cancelled handle is stale and cannot release the block.
    try std.testing.expectError(error.StaleHandle, topic.arena.validate(cancelled));
    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());

    var next = try publisher.loan();
    try std.testing.expect(next.handle.generation != cancelled.generation);
    publisher.cancel(&next);
}

test "topic: direct loans are exclusive across scalar and batch APIs" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-exclusive",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 2,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loan = try publisher.loan();
    var stale = loan;
    try std.testing.expectError(error.Exhausted, publisher.loan());
    var batch: [2]Loan = undefined;
    try std.testing.expectEqual(@as(usize, 0), publisher.loanBatch(&batch));
    publisher.cancel(&loan);

    try std.testing.expectEqual(@as(usize, 1), try publisher.loanBatchSized(&batch, 1));
    // A stale copy cannot cancel or publish the current loan.
    publisher.cancel(&stale);
    try std.testing.expectError(error.Exhausted, publisher.loan());
    stale.state = .loaned;
    try std.testing.expectError(error.InvalidState, publisher.publish(&stale));
    batch[0].payload[0] = 0x5a;
    try std.testing.expectEqual(@as(usize, 1), try publisher.publishBatch(batch[0..1]));
    var received = (try subscriber.take()).?;
    try std.testing.expectEqual(@as(u8, 0x5a), received.payload[0]);
    received.release();
    var next = try publisher.loan();
    publisher.cancel(&next);
    try std.testing.expectEqual(@as(u64, 1), topic.stats().free_blocks);
}

test "topic: direct stats report the queued sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-stats",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("q"));
    try std.testing.expectEqual(@as(u64, 1), topic.stats().queued);
    var received = (try subscriber.take()).?;
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
    received.release();
    try std.testing.expectEqual(@as(u64, 1), topic.stats().free_blocks);
}

test "topic: direct takeBlocking is woken by a publish" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-wake",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    const Producer = struct {
        fn run(target: *Topic) void {
            platform.sleepNanos(2_000_000);
            var publisher = target.publisher();
            _ = publisher.publishSlice("direct wake") catch {};
        }
    };
    const producer = try std.Thread.spawn(.{}, Producer.run, .{topic});
    defer producer.join();

    var subscriber = topic.subscriber();
    var received = (try subscriber.takeBlocking(1_000_000_000)) orelse return error.MissingSample;
    defer received.release();
    try std.testing.expectEqualStrings("direct wake", received.payload);
}

test "topic: direct eligibility is restricted to safe configurations" {
    var not_keep_all = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-no-history",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .qos = .{ .history = .keep_last, .depth = 2, .overflow = .block },
    });
    defer not_keep_all.deinit();
    try std.testing.expect(!not_keep_all.direct);

    var not_spsc = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-no-spsc",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer not_spsc.deinit();
    try std.testing.expect(!not_spsc.direct);

    var transient = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-transient",
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block, .durability = .transient_local },
    });
    defer transient.deinit();
    try std.testing.expect(!transient.direct);
}

test "topic: direct handoff two-thread stress preserves every message" {
    const iterations: usize = 200_000;
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-direct-stress",
        .block_size = 128,
        .block_count = 1,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.direct);

    const Context = struct {
        topic: *Topic,
        iterations: usize,
        ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn producer(ctx: *@This()) void {
            var publisher = ctx.topic.publisher();
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var sequence: u64 = 0;
            while (sequence < ctx.iterations) : (sequence += 1) {
                var loan = publisher.loan() catch {
                    std.atomic.spinLoopHint();
                    sequence -%= 1;
                    continue;
                };
                const bytes = std.mem.asBytes(&sequence);
                @memcpy(loan.payload[0..bytes.len], bytes);
                loan.setLength(bytes.len) catch {
                    publisher.cancel(&loan);
                    ctx.failed.store(true, .release);
                    return;
                };
                const result = publisher.publish(&loan) catch {
                    publisher.cancel(&loan);
                    ctx.failed.store(true, .release);
                    return;
                };
                if (result != .published) {
                    publisher.cancel(&loan);
                    ctx.failed.store(true, .release);
                    return;
                }
            }
        }

        fn consumer(ctx: *@This()) void {
            var subscriber = ctx.topic.subscriber();
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var expected: u64 = 0;
            while (expected < ctx.iterations) {
                var received = (subscriber.takeSpinBlocking(5_000_000_000, 1_000_000) catch {
                    ctx.failed.store(true, .release);
                    return;
                }) orelse {
                    ctx.failed.store(true, .release);
                    return;
                };
                const value = std.mem.bytesToValue(u64, received.payload[0..8]);
                if (value != expected) {
                    received.release();
                    ctx.failed.store(true, .release);
                    return;
                }
                received.release();
                expected += 1;
            }
        }
    };

    var ctx = Context{ .topic = topic, .iterations = iterations };
    const consumer_thread = try std.Thread.spawn(.{}, Context.consumer, .{&ctx});
    const producer_thread = try std.Thread.spawn(.{}, Context.producer, .{&ctx});
    producer_thread.join();
    consumer_thread.join();

    try std.testing.expect(!ctx.failed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
}

test "topic: flat free list repeated batch reuse" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-flat-reuse",
        .block_size = 128,
        .block_count = 256,
        .ring_capacity = 256,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loans: [32]Loan = undefined;
    var batch: [32]Received = undefined;

    var i: usize = 0;
    while (i < 20000) : (i += 32) {
        const count = publisher.loanBatch(&loans);
        try std.testing.expectEqual(@as(usize, 32), count);
        for (loans[0..count]) |*loan| try loan.setLength(8);
        const pushed = try publisher.publishBatch(loans[0..count]);
        try std.testing.expectEqual(@as(usize, 32), pushed);
        const taken = try subscriber.takeBatch(&batch);
        try std.testing.expectEqual(@as(usize, 32), taken);
        Received.releaseBatch(batch[0..taken]);
    }
}

test "topic: producer clamps an overrun free list" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-flat-clamp",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);

    // Forge a corrupted free list: all eight entries are free, but the tail
    // claims sixteen. The consumer no longer loads `free_head` on its push
    // path, so the producer must clamp instead of reading overwritten slots.
    topic.header.free_tail.store(16, .release);

    var publisher = topic.publisher();
    var loans: [8]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 1);
    try std.testing.expectEqual(@as(usize, 8), count);

    var seen = [_]bool{false} ** 8;
    for (loans[0..count]) |loan| {
        const relative = loan.handle.offset - topic.header.data_offset;
        const index: usize = @intCast(relative / topic.header.block_size);
        try std.testing.expect(index < seen.len);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
    }
}

test "topic: flat free list two-thread batch stress" {
    const iterations: usize = 200_000;
    const batch_size: usize = 8;
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-flat-stress",
        .block_size = 128,
        .block_count = 64,
        .ring_capacity = 64,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);

    const Context = struct {
        topic: *Topic,
        iterations: usize,
        ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn producer(ctx: *@This()) void {
            var publisher = ctx.topic.publisher();
            var loans: [batch_size]Loan = undefined;
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var sequence: u64 = 0;
            while (sequence < ctx.iterations) {
                const want = @min(batch_size, ctx.iterations - sequence);
                const count = publisher.loanBatch(loans[0..want]);
                if (count == 0) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                for (loans[0..count], 0..) |*loan, index| {
                    var value = sequence + index;
                    @memcpy(loan.payload[0..8], std.mem.asBytes(&value));
                    loan.setLength(8) catch {
                        publisher.cancel(loan);
                        ctx.failed.store(true, .release);
                        return;
                    };
                }
                const pushed = publisher.publishBatch(loans[0..count]) catch {
                    for (loans[0..count]) |*loan| publisher.cancel(loan);
                    ctx.failed.store(true, .release);
                    return;
                };
                sequence += pushed;
                for (loans[pushed..count]) |*loan| publisher.cancel(loan);
                if (pushed == 0) std.atomic.spinLoopHint();
            }
        }

        fn consumer(ctx: *@This()) void {
            var subscriber = ctx.topic.subscriber();
            var batch: [batch_size]Received = undefined;
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var expected: u64 = 0;
            while (expected < ctx.iterations) {
                var count = subscriber.takeBatch(&batch) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (count == 0) {
                    const received = (subscriber.takeSpinBlocking(5_000_000_000, 1_000_000) catch {
                        ctx.failed.store(true, .release);
                        return;
                    }) orelse {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    batch[0] = received;
                    count = 1;
                }
                for (batch[0..count]) |sample| {
                    const value = std.mem.bytesToValue(u64, sample.payload[0..8]);
                    if (value != expected) {
                        Received.releaseBatch(batch[0..count]);
                        ctx.failed.store(true, .release);
                        return;
                    }
                    expected += 1;
                }
                Received.releaseBatch(batch[0..count]);
            }
        }
    };

    var ctx = Context{ .topic = topic, .iterations = iterations };
    const consumer_thread = try std.Thread.spawn(.{}, Context.consumer, .{&ctx});
    const producer_thread = try std.Thread.spawn(.{}, Context.producer, .{&ctx});
    producer_thread.join();
    consumer_thread.join();

    try std.testing.expect(!ctx.failed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
    try std.testing.expectEqual(topic.stats().block_count, topic.stats().free_blocks);
}

test "topic: mixed inline and block batch two-thread stress" {
    const rounds: usize = 20_000;
    const per_round: usize = 8; // four inline + four block samples
    const half: usize = per_round / 2;
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-mixed-stress",
        .block_size = 128,
        .block_count = 64,
        .ring_capacity = 64,
        .spsc = true,
        .inline_max_bytes = 8,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    const Context = struct {
        topic: *Topic,
        rounds: usize,
        ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn payload(buf: []u8, prefix: u8, sequence: usize) []const u8 {
            return std.fmt.bufPrint(buf, "{c}{d}", .{ prefix, sequence }) catch {
                return buf[0..0];
            };
        }

        fn producer(ctx: *@This()) void {
            var publisher = ctx.topic.publisher();
            var loans: [half]Loan = undefined;
            var inline_bufs: [half][16]u8 = undefined;
            var inline_slices: [half][]const u8 = undefined;
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            var round: usize = 0;
            while (round < ctx.rounds) : (round += 1) {
                const base = round * half;
                for (&inline_slices, 0..) |*slice, index| {
                    slice.* = payload(&inline_bufs[index], 'i', base + index);
                }
                var inline_done: usize = 0;
                while (inline_done < half) {
                    const pushed = publisher.publishSliceBatch(inline_slices[inline_done..]) catch {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    if (pushed == 0) {
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    inline_done += pushed;
                }

                var block_done: usize = 0;
                while (block_done < half) {
                    const want = half - block_done;
                    const count = publisher.loanBatch(loans[0..want]);
                    if (count == 0) {
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    for (loans[0..count], 0..) |*loan, index| {
                        const bytes = payload(loan.payload[0..16], 'b', base + block_done + index);
                        loan.setLength(bytes.len) catch {
                            publisher.cancel(loan);
                            ctx.failed.store(true, .release);
                            return;
                        };
                    }
                    const pushed = publisher.publishBatch(loans[0..count]) catch {
                        for (loans[0..count]) |*loan| publisher.cancel(loan);
                        ctx.failed.store(true, .release);
                        return;
                    };
                    block_done += pushed;
                    for (loans[pushed..count]) |*loan| publisher.cancel(loan);
                    if (pushed == 0) std.atomic.spinLoopHint();
                }
            }
        }

        fn consumer(ctx: *@This()) void {
            var subscriber = ctx.topic.subscriber();
            var batch: [16]Received = undefined;
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (ctx.ready.load(.acquire) < 2) std.atomic.spinLoopHint();

            const total = ctx.rounds * per_round;
            var expected: usize = 0;
            while (expected < total) {
                var count = subscriber.takeBatch(&batch) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (count == 0) {
                    const received = (subscriber.takeSpinBlocking(5_000_000_000, 1_000_000) catch {
                        ctx.failed.store(true, .release);
                        return;
                    }) orelse {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    batch[0] = received;
                    count = 1;
                }
                for (batch[0..count]) |sample| {
                    const round = expected / per_round;
                    const position = expected % per_round;
                    const sequence = round * half + (position % half);
                    var expected_buf: [16]u8 = undefined;
                    const expected_payload = payload(&expected_buf, if (position < half) 'i' else 'b', sequence);
                    const expected_kind: abi.MessageKind =
                        if (position < half) .inline_payload else .data;
                    if (sample.kind != expected_kind or
                        !std.mem.eql(u8, sample.payload, expected_payload))
                    {
                        Received.releaseBatch(batch[0..count]);
                        ctx.failed.store(true, .release);
                        return;
                    }
                    expected += 1;
                }
                Received.releaseBatch(batch[0..count]);
            }
        }
    };

    var ctx = Context{ .topic = topic, .rounds = rounds };
    const consumer_thread = try std.Thread.spawn(.{}, Context.consumer, .{&ctx});
    const producer_thread = try std.Thread.spawn(.{}, Context.producer, .{&ctx});
    producer_thread.join();
    consumer_thread.join();

    try std.testing.expect(!ctx.failed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
    try std.testing.expectEqual(topic.stats().block_count, topic.stats().free_blocks);
}

test "topic: compact ring packs two handles per slot" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-compact",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);
    try std.testing.expectEqual(@as(u64, 8), topic.ring.logicalCapacity());

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    // Single-entry path: one handle in the first compact slot half.
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("single"));
    var one = (try subscriber.take()) orelse return error.MissingSample;
    try std.testing.expectEqualStrings("single", one.payload);
    one.release();

    // Batch path: two handles share each 64-byte slot.
    var loans: [4]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 5);
    try std.testing.expectEqual(@as(usize, 4), count);
    for (loans[0..count], 0..) |*loan, index| {
        @memset(loan.payload[0..5], 'a' + @as(u8, @intCast(index)));
    }
    try std.testing.expectEqual(@as(usize, 4), try publisher.publishBatch(loans[0..count]));

    var batch: [4]Received = undefined;
    const taken = try subscriber.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 4), taken);
    defer Received.releaseBatch(batch[0..taken]);
    for (batch[0..taken], 0..) |received, index| {
        const expected: u8 = 'a' + @as(u8, @intCast(index));
        try std.testing.expectEqual(@as(usize, 5), received.payload.len);
        for (received.payload) |byte| try std.testing.expectEqual(expected, byte);
    }

    // A timestamp-consuming QoS cannot attach to a compact segment.
    const fd = std.c.dup(topic.segmentFd());
    if (fd < 0) return error.DupFailed;
    try std.testing.expectError(
        error.InvalidConfiguration,
        Topic.attach(std.testing.allocator, fd, .{
            .history = .keep_all,
            .overflow = .block,
            .deadline_ns = 1_000_000,
        }),
    );
}

test "topic: compact ring survives reclaim" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-compact-reclaim",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("before"));
    var first = (try subscriber.take()) orelse return error.MissingSample;
    try std.testing.expectEqualStrings("before", first.payload);
    first.release();

    // Reclaim bumps the segment generation and zeroes the compact slots; the
    // publisher/subscriber caches must refresh on their next operation.
    try topic.reclaim(true);
    try std.testing.expect(topic.compact_ring);

    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("after"));
    var second = (try subscriber.take()) orelse return error.MissingSample;
    defer second.release();
    try std.testing.expectEqualStrings("after", second.payload);
}

test "topic: flat free list works across an attached segment" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-flat-attach",
        .block_size = 128,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);

    const fd = std.c.dup(topic.segmentFd());
    if (fd < 0) return error.DupFailed;
    var attached = try Topic.attach(std.testing.allocator, fd, .{ .history = .keep_all, .overflow = .block });
    defer attached.deinit();
    try std.testing.expect(attached.arena.flat);

    var publisher = attached.publisher();
    var subscriber = topic.subscriber();

    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var loan = try publisher.loan();
        var value = i;
        @memcpy(loan.payload[0..8], std.mem.asBytes(&value));
        try loan.setLength(8);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));

        var received = (try subscriber.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(@as(usize, i), std.mem.bytesToValue(u64, received.payload[0..8]));
        received.release();
    }
}

test "topic: trusted_local skips generation checks until the segment is shared" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-trusted-local",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .trusted_local = true,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.arena.flat);
    try std.testing.expect(topic.arena.trusted_local);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loan = try publisher.loan();
    try loan.setLength(1);
    loan.payload[0] = 7;
    try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));

    var received = (try subscriber.take()) orelse return error.MissingSample;
    const stale = received.handle;
    received.release();

    // Trusted local mode: the freed handle is accepted because the segment is
    // not shared and the ring slot is the publication signal.
    _ = try topic.arena.validate(stale);

    // Sharing the segment restores the generation check, so the same handle is
    // rejected as stale.
    topic.markShared();
    try std.testing.expectError(error.StaleHandle, topic.arena.validate(stale));

    // The default configuration never takes the shortcut.
    var checked = try Topic.create(std.testing.allocator, .{
        .name = "topic-checked-local",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer checked.deinit();
    try std.testing.expect(!checked.arena.trusted_local);

    var checked_publisher = checked.publisher();
    var checked_subscriber = checked.subscriber();
    var checked_loan = try checked_publisher.loan();
    try checked_loan.setLength(1);
    try std.testing.expectEqual(PublishResult.published, try checked_publisher.publish(&checked_loan));
    var checked_received = (try checked_subscriber.take()) orelse return error.MissingSample;
    const checked_stale = checked_received.handle;
    checked_received.release();
    try std.testing.expectError(error.StaleHandle, checked.arena.validate(checked_stale));
}

test "topic: fan-out delivers every sample to every subscriber" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout",
        .block_size = 256,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 3,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.fanout);

    var sub_a = try topic.subscribe();
    defer sub_a.deinit();
    var sub_b = try topic.subscribe();
    defer sub_b.deinit();
    var sub_c = try topic.subscribe();
    defer sub_c.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 5) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    const subs = [_]*Subscriber{ &sub_a, &sub_b, &sub_c };
    for (subs) |sub| {
        var expected: u8 = 0;
        while (expected < 5) : (expected += 1) {
            var received = (try sub.take()) orelse return error.MissingSample;
            try std.testing.expectEqual(expected, received.payload[0]);
            received.release();
        }
    }
    try std.testing.expectEqual(@as(u64, 16), topic.stats().free_blocks);
}

test "topic: fan-out slow subscriber drops oldest without affecting others" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-slow",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 2,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_oldest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var slow = try topic.subscribe();
    defer slow.deinit();
    var fast = try topic.subscribe();
    defer fast.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 4) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    // Both rings hold only the last two samples.
    var expected: u8 = 2;
    while (expected < 4) : (expected += 1) {
        var a = (try slow.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(expected, a.payload[0]);
        a.release();
        var b = (try fast.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(expected, b.payload[0]);
        b.release();
    }
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
}

test "topic: fan-out detach releases queued samples and frees the slot" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-detach",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var leaving = try topic.subscribe();
    var staying = try topic.subscribe();
    defer staying.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 3) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    leaving.deinit();
    // The leaving subscriber's three queued references are released.
    try std.testing.expectEqual(@as(u64, 5), topic.stats().free_blocks);

    value = 0;
    while (value < 3) : (value += 1) {
        var received = (try staying.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);

    // The freed slot can be claimed again.
    var replacement = try topic.subscribe();
    replacement.deinit();
}

test "topic: fan-out late joiner replays history" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-history",
        .block_size = 128,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .history_depth = 4,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var early = try topic.subscribe();
    defer early.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 6) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    var late = try topic.subscribe();
    defer late.deinit();
    value = 2;
    while (value < 6) : (value += 1) {
        var received = (try late.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }
    try std.testing.expectEqual(@as(?Received, null), try late.take());

    value = 0;
    while (value < 6) : (value += 1) {
        var received = (try early.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }
    // The four history slots still own references until they are overwritten.
    try std.testing.expectEqual(@as(u64, 12), topic.stats().free_blocks);
}

test "topic: fan-out reaps a dead subscriber" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-reap",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var dead = try topic.subscribe();
    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 2) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    const slot = &topic.segment.subscriberSlots()[dead.slot_index];
    slot.pid = 999_999_999;
    try std.testing.expectEqual(@as(usize, 1), topic.reapDeadSubscribers());
    try std.testing.expectEqual(abi.subscriber_free, slot.state.load(.acquire));
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
    dead.deinit();
}

test "topic: fan-out does not reap a live idle subscriber" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-idle",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var idle = try topic.subscribe();
    defer idle.deinit();
    const slot = &topic.segment.subscriberSlots()[idle.slot_index];
    // A live process that simply has not called take() for a long time must
    // keep its slot; the TTL is only a fallback for untracked local owners.
    slot.last_seen_ns.store(platform.epochNanos() -% 3_600 * std.time.ns_per_s, .release);
    try std.testing.expectEqual(@as(usize, 0), topic.reapDeadSubscribers());
    try std.testing.expectEqual(abi.subscriber_active, slot.state.load(.acquire));
}

test "topic: fan-out membership epoch refreshes after same-count detach/attach" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-epoch",
        .block_size = 128,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 3,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    var first = try topic.subscribe();
    var second = try topic.subscribe();
    defer second.deinit();
    var publisher = topic.publisher();

    // Initialize the publisher snapshot with two active subscribers.
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("one"));
    first.deinit();
    // The active count goes 2 -> 1 -> 2, so a count-only snapshot would stay
    // stale and never include slot 2.
    var third = try topic.subscribe();
    defer third.deinit();
    try std.testing.expectEqual(PublishResult.published, try publisher.publishSlice("two"));

    var second_one = (try second.take()) orelse return error.MissingSample;
    try std.testing.expectEqualStrings("one", second_one.payload);
    second_one.release();
    var second_two = (try second.take()) orelse return error.MissingSample;
    try std.testing.expectEqualStrings("two", second_two.payload);
    second_two.release();
    var third_two = (try third.take()) orelse return error.MissingSample;
    try std.testing.expectEqualStrings("two", third_two.payload);
    third_two.release();
}

test "topic: attached fan-out subscribers inherit the creator overflow policy" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-overflow-attach",
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 2,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    const duplicate = std.c.dup(topic.segmentFd());
    if (duplicate < 0) return error.DupFailed;
    const attached = try Topic.attach(std.testing.allocator, duplicate, .{});
    defer attached.deinit();
    try std.testing.expectEqual(qos_mod.OverflowPolicy.drop_newest, attached.subscriber_overflow);

    var subscriber = try attached.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    var value: u8 = 0;
    // Compact fan-out slots hold two handles each, so a two-slot ring has
    // four logical entries. Publish two more to exercise overflow.
    while (value < 6) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        const result = try publisher.publish(&loan);
        if (value < 4) {
            try std.testing.expectEqual(PublishResult.published, result);
        } else {
            try std.testing.expectEqual(PublishResult.dropped_newest, result);
        }
    }

    value = 0;
    while (value < 4) : (value += 1) {
        var received = (try subscriber.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }
    try std.testing.expectEqual(@as(?Received, null), try subscriber.take());
}

test "topic: reclaimIfStale resets a dead owner's topic" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-stale-owner",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    try std.testing.expect(!topic.reclaimIfStale());
    topic.header.owner_pid = 999_999_999;
    try std.testing.expect(topic.reclaimIfStale());
    try std.testing.expectEqual(@as(u64, 8), topic.header.free_count.load(.acquire));
}

test "topic: user header and payload alignment round trip" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-user-header",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .user_header_bytes = 16,
        .payload_alignment = 64,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expectEqual(@as(u64, 128), topic.arena.payload_offset);

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var loan = try publisher.loan();
    @memcpy(loan.userHeader()[0..4], "hdr!");
    @memcpy(loan.payload[0..4], "data");
    try loan.setLength(4);
    try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));

    var received = (try subscriber.take()) orelse return error.MissingSample;
    defer received.release();
    try std.testing.expectEqual(@as(usize, 16), received.userHeader().len);
    try std.testing.expectEqualStrings("hdr!", received.userHeader()[0..4]);
    try std.testing.expectEqualStrings("data", received.payload);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(received.payload.ptr) % 64);
}

test "topic: compact fan-out rings deliver to every subscriber" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-compact",
        .block_size = 256,
        .block_count = 16,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.fanout);
    try std.testing.expect(topic.compact_ring);

    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();

    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 6) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(PublishResult.published, try publisher.publish(&loan));
    }

    for ([_]*Subscriber{ &first, &second }) |sub| {
        value = 0;
        while (value < 6) : (value += 1) {
            var received = (try sub.take()) orelse return error.MissingSample;
            try std.testing.expectEqual(value, received.payload[0]);
            received.release();
        }
    }
    try std.testing.expectEqual(@as(u64, 16), topic.stats().free_blocks);
}

test "topic: compact fan-out batch delivers every sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-batch",
        .block_size = 128,
        .block_count = 32,
        .ring_capacity = 16,
        .spsc = true,
        .track_stats = false,
        .max_subscribers = 3,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);

    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();
    var third = try topic.subscribe();
    defer third.deinit();

    var publisher = topic.publisher();
    var loans: [20]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 20);
    try std.testing.expectEqual(@as(usize, 20), count);
    for (loans[0..count], 0..) |*loan, index| {
        loan.payload[0] = @intCast(index);
    }
    try std.testing.expectEqual(@as(usize, 20), try publisher.publishBatchTrusted(loans[0..count]));

    for ([_]*Subscriber{ &first, &second, &third }) |sub| {
        var batch: [20]Received = undefined;
        const taken = try sub.takeBatch(&batch);
        try std.testing.expectEqual(@as(usize, 20), taken);
        for (batch[0..taken], 0..) |received, index| {
            try std.testing.expectEqual(@as(u8, @intCast(index)), received.payload[0]);
        }
        Received.releaseBatch(batch[0..taken]);
    }
}

test "topic: generic SPSC fan-out batch delivers every sample" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-batch-generic",
        .block_size = 256,
        .block_count = 32,
        .ring_capacity = 16,
        .spsc = true,
        .track_stats = false,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_newest,
        // A lifespan forces timestamps, which disables the compact ring.
        .qos = .{ .history = .keep_all, .overflow = .block, .lifespan_ns = std.time.ns_per_s },
    });
    defer topic.deinit();
    try std.testing.expect(!topic.compact_ring);

    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();

    var publisher = topic.publisher();
    var loans: [8]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 8);
    try std.testing.expectEqual(@as(usize, 8), count);
    for (loans[0..count], 0..) |*loan, index| loan.payload[0] = @intCast(index);
    try std.testing.expectEqual(@as(usize, 8), try publisher.publishBatchTrusted(loans[0..count]));

    for ([_]*Subscriber{ &first, &second }) |sub| {
        var batch: [8]Received = undefined;
        const taken = try sub.takeBatch(&batch);
        try std.testing.expectEqual(@as(usize, 8), taken);
        for (batch[0..taken], 0..) |received, index| {
            try std.testing.expectEqual(@as(u8, @intCast(index)), received.payload[0]);
        }
        Received.releaseBatch(batch[0..taken]);
    }
}

test "topic: compact fan-out batch reads the subscriber ring, not the legacy ring" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-batch-ring",
        .block_size = 128,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = false,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);

    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();

    var publisher = topic.publisher();
    var loans: [2]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 2);
    try std.testing.expectEqual(@as(usize, 2), count);
    loans[0].payload[0] = 10;
    loans[1].payload[0] = 11;
    try std.testing.expectEqual(@as(usize, 2), try publisher.publishBatchTrusted(loans[0..count]));

    // Poison the legacy ring (slot 0) with a foreign handle. A batch take
    // that accidentally reads `topic.ring` instead of the subscriber's own
    // ring fails validation; the correct path reads slot 1 and succeeds.
    topic.ring.slots[0].payload.handle = .{
        .segment_id = 0,
        .generation = 0,
        .offset = 0,
        .length = 0,
    };

    var batch: [2]Received = undefined;
    const taken = try second.takeBatch(&batch);
    try std.testing.expectEqual(@as(usize, 2), taken);
    try std.testing.expectEqual(@as(u8, 10), batch[0].payload[0]);
    try std.testing.expectEqual(@as(u8, 11), batch[1].payload[0]);
    Received.releaseBatch(batch[0..taken]);
}

test "topic: compact fan-out publishBatch validates non-trusted loans" {
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "topic-fanout-batch-untrusted",
        .block_size = 128,
        .block_count = 32,
        .ring_capacity = 16,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try std.testing.expect(topic.compact_ring);

    var first = try topic.subscribe();
    defer first.deinit();
    var second = try topic.subscribe();
    defer second.deinit();

    var publisher = topic.publisher();
    var loans: [8]Loan = undefined;
    const count = try publisher.loanBatchSized(&loans, 8);
    try std.testing.expectEqual(@as(usize, 8), count);

    // An oversized first loan fails validation before any block is mutated,
    // and the per-loan fallback reports the same error.
    loans[0].handle.length = topic.arena.payloadCapacity() + 1;
    try std.testing.expectError(error.PayloadTooLarge, publisher.publishBatch(loans[0..count]));
    // Restore the length so cancel can validate the handle again.
    loans[0].handle.length = 0;
    for (loans[0..count]) |*loan| publisher.cancel(loan);

    // A valid batch publishes every sample to every subscriber and counts
    // each block once in the statistics.
    const fresh = try publisher.loanBatchSized(&loans, 8);
    try std.testing.expectEqual(@as(usize, 8), fresh);
    for (loans[0..fresh], 0..) |*loan, index| loan.payload[0] = @intCast(index);
    try std.testing.expectEqual(@as(usize, 8), try publisher.publishBatch(loans[0..fresh]));
    try std.testing.expectEqual(@as(u64, 8), topic.stats().published_total);

    for ([_]*Subscriber{ &first, &second }) |sub| {
        var batch: [8]Received = undefined;
        const taken = try sub.takeBatch(&batch);
        try std.testing.expectEqual(@as(usize, 8), taken);
        for (batch[0..taken], 0..) |received, index| {
            try std.testing.expectEqual(@as(u8, @intCast(index)), received.payload[0]);
        }
        Received.releaseBatch(batch[0..taken]);
    }
    try std.testing.expectEqual(@as(u64, 32), topic.stats().free_blocks);
}

test "topic: failed QoS attach closes its adopted descriptor" {
    const topic = try Topic.create(std.testing.allocator, .{ .name = "attach-qos-failure", .block_size = 4096, .block_count = 2, .ring_capacity = 2 });
    defer topic.deinit();
    const fd = std.c.dup(topic.segmentFd());
    if (fd < 0) return error.DupFailed;
    try std.testing.expectError(error.InvalidDepth, Topic.attach(std.testing.allocator, fd, .{ .depth = 0 }));
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(fd, std.c.F.GETFD));
}

test "topic: retained mapping pins outlive subscriber detach" {
    const topic = try Topic.create(std.testing.allocator, .{ .name = "mapping-retain", .block_size = 4096, .block_count = 2, .ring_capacity = 2, .max_subscribers = 2 });
    defer topic.deinit();
    var publisher = topic.publisher();
    var subscriber = try topic.subscribe();
    _ = try publisher.publishSlice("pin");
    var sample = (try subscriber.take()).?;
    sample.pinMapping();
    sample.pinMapping();
    var retained = try sample.retain();
    try std.testing.expectEqual(@as(usize, 2), topic.mapping_pins.load(.acquire));
    subscriber.deinit();
    sample.release();
    try std.testing.expectEqual(@as(usize, 1), topic.mapping_pins.load(.acquire));
    try std.testing.expectEqualStrings("pin", retained.payload);
    retained.release();
    retained.release();
    try std.testing.expectEqual(@as(usize, 0), topic.mapping_pins.load(.acquire));
}

test "topic: batch release drops mapping pins after returning all blocks" {
    const topic = try Topic.create(std.testing.allocator, .{ .name = "mapping-batch", .block_size = 4096, .block_count = 2, .ring_capacity = 2 });
    defer topic.deinit();
    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    _ = try publisher.publishSlice("one");
    _ = try publisher.publishSlice("two");
    var samples = [_]Received{ (try subscriber.take()).?, (try subscriber.take()).? };
    for (&samples) |*sample| sample.pinMapping();
    Received.releaseBatch(&samples);
    try std.testing.expectEqual(@as(usize, 0), topic.mapping_pins.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), topic.header.free_count.load(.acquire));
    Received.releaseBatch(&samples);
}
