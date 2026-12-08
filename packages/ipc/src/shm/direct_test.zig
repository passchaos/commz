//! Actual direct ownership tests, including abrupt process exit points.
const std = @import("std");
const abi = @import("../abi.zig");
const topic_mod = @import("topic.zig");
const Topic = topic_mod.Topic;
const gpa = std.testing.allocator;
const config: topic_mod.CreateConfig = .{ .name = "direct-recovery", .block_size = 4096, .block_count = 1, .ring_capacity = 2, .spsc = true, .qos = .{ .history = .keep_all, .overflow = .block } };

const Phase = enum { loaned, loan_accounting, taken, retained, generation_clear, released, gate_owner };
fn childExit(phase: Phase) !void {
    const topic = try Topic.create(gpa, config);
    defer topic.deinit();
    try std.testing.expect(topic.arena.recover_direct);
    var publisher = topic.publisher();
    if (phase != .loaned and phase != .loan_accounting) _ = try publisher.publishSlice("gone");
    var ready: [2]c_int = undefined;
    if (std.c.pipe(&ready) != 0) return error.PipeFailed;
    defer _ = std.c.close(ready[0]);
    defer _ = std.c.close(ready[1]);
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        _ = std.c.close(ready[0]);
        const fd = std.c.dup(topic.segmentFd());
        if (fd < 0) std.c._exit(10);
        const attached = Topic.attach(gpa, fd, config.qos) catch std.c._exit(11);
        if (phase == .loaned or phase == .loan_accounting) {
            var producer = attached.publisher();
            var loan = producer.loan() catch std.c._exit(12);
            @memcpy(loan.payload[0..4], "gone");
            // Reproduce the valid crash image after ownership was claimed
            // but before the free-count update completed.
            if (phase == .loan_accounting) attached.header.free_count.store(1, .release);
        } else {
            var subscriber = attached.subscribe() catch std.c._exit(13);
            var sample = (subscriber.take() catch std.c._exit(14)) orelse std.c._exit(15);
            if (!std.mem.eql(u8, sample.payload, "gone")) std.c._exit(16);
            if (phase == .retained) _ = sample.retain() catch std.c._exit(17);
            if (phase == .generation_clear) _ = sample.block.?.generation.fetchAdd(1, .acq_rel);
            if (phase == .released) sample.release();
            if (phase == .gate_owner) attached.header.recovery_gate.store(attached.segment.process_identity, .release);
        }
        const signal = [1]u8{42};
        if (std.c.write(ready[1], &signal, 1) != 1) std.c._exit(18);
        std.c._exit(0);
    }
    var joined = false;
    defer if (!joined) {
        _ = std.c.kill(child, .KILL);
        _ = std.c.waitpid(child, null, 0);
    };
    var poll: std.c.pollfd = .{ .fd = ready[0], .events = std.c.POLL.IN, .revents = 0 };
    if (std.c.poll(@ptrCast(&poll), 1, 5000) != 1) return error.ChildTimedOut;
    var signal: [1]u8 = undefined;
    if (std.c.read(ready[0], &signal, 1) != 1 or signal[0] != 42) return error.ChildFailed;
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    joined = true;
    try std.testing.expectEqual(@as(c_int, 0), status);
    const reaped = topic.reapDeadSubscribers();
    try std.testing.expectEqual(@as(usize, if (phase == .released) 0 else 1), reaped);
    try std.testing.expectEqual(@as(u64, 1), topic.header.free_count.load(.acquire));
    var loan = try publisher.loan();
    publisher.cancel(&loan);
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    _ = try publisher.publishSlice("next");
    var next = (try subscriber.take()).?;
    defer next.release();
    try std.testing.expectEqualStrings("next", next.payload);
}

test "direct recovery: producer dies with an unpublished shared loan" {
    try childExit(.loaned);
}
test "direct recovery: interrupted allocation accounting does not double the free count" {
    try childExit(.loan_accounting);
}
test "direct recovery: borrower dies with a taken sample" {
    try childExit(.taken);
}
test "direct recovery: retained views share the dead borrower reference" {
    try childExit(.retained);
}
test "direct recovery: exit during generation invalidation is recoverable" {
    try childExit(.generation_clear);
}
test "direct recovery: exit after last release does not double return" {
    try childExit(.released);
}

test "direct recovery: detach retains live views and rejects stale releases" {
    const topic = try Topic.create(gpa, config);
    defer topic.deinit();
    var publisher = topic.publisher();
    var subscriber = try topic.subscribe();
    _ = try publisher.publishSlice("live");
    var sample = (try subscriber.take()).?;
    var retained = try sample.retain();
    subscriber.deinit();
    try std.testing.expectError(error.TooManySubscribers, topic.subscribe());
    var bad = sample;
    bad.handle.generation +%= 1;
    bad.release();
    sample.release();
    try std.testing.expectError(error.Exhausted, publisher.loan());
    try std.testing.expectEqualStrings("live", retained.payload);
    retained.release();
    var replacement = try topic.subscribe();
    defer replacement.deinit();
    var loan = try publisher.loan();
    publisher.cancel(&loan);
}

test "direct recovery: an exited maintenance owner does not block recovery" {
    try childExit(.gate_owner);
}

test "direct recovery: force reclaim preserves a live producer and subscriber" {
    const topic = try Topic.create(gpa, config);
    defer topic.deinit();
    var publisher = topic.publisher();
    var loan = try publisher.loan();
    const generation = loan.handle.generation;
    try std.testing.expectError(error.BorrowersAlive, topic.reclaim(true));
    try std.testing.expectEqual(generation, loan.handle.generation);
    publisher.cancel(&loan);
    var subscriber = try topic.subscribe();
    try std.testing.expectError(error.BorrowersAlive, topic.reclaim(true));
    _ = try publisher.publishSlice("held");
    var received = (try subscriber.take()).?;
    subscriber.deinit();
    try std.testing.expectError(error.BorrowersAlive, topic.reclaim(true));
    try std.testing.expectEqualStrings("held", received.payload);
    received.release();
    try topic.reclaim(true);
    var next = try publisher.loan();
    publisher.cancel(&next);
}

test "direct recovery: force reset does not alias a cancelled copied loan" {
    const topic = try Topic.create(gpa, config);
    defer topic.deinit();
    // A low, valid segment-generation seed makes the old rebase collision
    // deterministic without iterating toward a random 32-bit target.
    topic.header.generation = 1;
    var publisher = topic.publisher();
    var stale: topic_mod.Loan = undefined;
    // The old reset seeded block generation from segment generation. Reach
    // the exact value that its next post-reset allocation would reuse.
    const reset_alias_generation: u32 = @truncate(topic.header.generation +% 3);
    var reached_alias = false;
    for (0..8) |_| {
        var loan = try publisher.loan();
        stale = loan;
        publisher.cancel(&loan);
        if (stale.handle.generation == reset_alias_generation) {
            reached_alias = true;
            break;
        }
        try std.testing.expect(stale.handle.generation < reset_alias_generation);
    }
    try std.testing.expect(reached_alias);
    try topic.reclaim(true);
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var next = try publisher.loan();
    defer publisher.cancel(&next);
    @memcpy(next.payload[0..4], "next");
    try next.setLength(4);
    try std.testing.expectError(error.InvalidState, publisher.publish(&stale));
    publisher.cancel(&stale);
    try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publish(&next));
    var sample = (try subscriber.take()).?;
    defer sample.release();
    try std.testing.expectEqualStrings("next", sample.payload);
}

test "direct recovery: warmed publish take retain release has no allocation" {
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    const topic = try Topic.create(failing.allocator(), config);
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    var initial = try publisher.loan();
    publisher.cancel(&initial);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    defer {
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
    }
    for (0..64) |_| {
        var loan = try publisher.loan();
        @memcpy(loan.payload[0..4], "warm");
        try loan.setLength(4);
        _ = try publisher.publish(&loan);
        var sample = (try subscriber.take()).?;
        var retained = try sample.retain();
        sample.release();
        try std.testing.expectEqualStrings("warm", retained.payload);
        retained.release();
    }
    try std.testing.expect(!failing.has_induced_failure);
}

test "direct recovery: concurrent live-owner sweeps preserve every handoff" {
    const topic = try Topic.create(gpa, config);
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    var warmed = try publisher.loan();
    publisher.cancel(&warmed);
    const Sweeper = struct {
        topic: *Topic,
        stop: std.atomic.Value(bool) = .init(false),
        passes: std.atomic.Value(usize) = .init(0),
        reaped: std.atomic.Value(usize) = .init(0),
        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                _ = self.reaped.fetchAdd(self.topic.reapDeadSubscribers(), .monotonic);
                _ = self.passes.fetchAdd(1, .release);
                std.atomic.spinLoopHint();
            }
        }
    };
    var sweep = Sweeper{ .topic = topic };
    const thread = try std.Thread.spawn(.{}, Sweeper.run, .{&sweep});
    defer {
        sweep.stop.store(true, .release);
        thread.join();
    }
    while (sweep.passes.load(.acquire) == 0) std.atomic.spinLoopHint();
    for (0..1024) |i| {
        var loan: topic_mod.Loan = undefined;
        const deadline = std.time.ns_per_s + @as(u64, @intCast(@import("../platform.zig").monotonicNanos()));
        while (true) {
            loan = publisher.loan() catch |err| {
                if (err != error.Exhausted) return err;
                if (@import("../platform.zig").monotonicNanos() > deadline) return error.SweepStarvedProducer;
                std.atomic.spinLoopHint();
                continue;
            };
            break;
        }
        std.mem.writeInt(u64, loan.payload[0..8], i, .little);
        try loan.setLength(8);
        _ = try publisher.publish(&loan);
        var sample = (try subscriber.take()).?;
        try std.testing.expectEqual(@as(u64, i), std.mem.readInt(u64, sample.payload[0..8], .little));
        var retained = try sample.retain();
        sample.release();
        try std.testing.expectEqual(@as(u64, i), std.mem.readInt(u64, retained.payload[0..8], .little));
        retained.release();
    }
    sweep.stop.store(true, .release);
    try std.testing.expectEqual(@as(usize, 0), sweep.reaped.load(.acquire));
}

test "direct recovery: idle spin fallback times out and wakes locally or through attached futex" {
    inline for (.{ false, true }) |attached_mode| {
        const topic = try Topic.create(gpa, config);
        defer topic.deinit();
        const attached = if (attached_mode) blk: {
            const fd = std.c.dup(topic.segmentFd());
            if (fd < 0) return error.DupFailed;
            break :blk try Topic.attach(gpa, fd, config.qos);
        } else topic;
        defer if (attached_mode) attached.deinit();
        var subscriber = try attached.subscribe();
        defer subscriber.deinit();
        try std.testing.expect((try subscriber.takeSpinBlocking(std.time.ns_per_ms, 0)) == null);
        try std.testing.expect(!topic.hasWaiters());
        const Waiter = struct {
            subscriber: *topic_mod.Subscriber,
            okay: bool = false,
            fn run(self: *@This()) void {
                var sample = (self.subscriber.takeSpinBlocking(std.time.ns_per_s, 0) catch return) orelse return;
                defer sample.release();
                self.okay = std.mem.eql(u8, sample.payload, "awake");
            }
        };
        var waiter = Waiter{ .subscriber = &subscriber };
        const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
        const deadline = @import("../platform.zig").monotonicNanos() + std.time.ns_per_s;
        while (!topic.hasWaiters() and @import("../platform.zig").monotonicNanos() < deadline) std.atomic.spinLoopHint();
        const registered = topic.hasWaiters();
        var publisher = topic.publisher();
        const published = publisher.publishSlice("awake");
        thread.join();
        try std.testing.expect(registered);
        try std.testing.expectEqual(topic_mod.PublishResult.published, try published);
        try std.testing.expect(waiter.okay);
        try std.testing.expect(!topic.hasWaiters());
    }
}
