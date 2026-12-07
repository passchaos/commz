//! Real process death at queue/borrow handoff boundaries.
const std = @import("std");
const builtin = @import("builtin");
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const topic_mod = @import("topic.zig");
const Topic = topic_mod.Topic;
const gpa = std.testing.allocator;

const Counter = struct {
    calls: usize = 0,
    fn allocator(self: *Counter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }
    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return gpa.rawAlloc(len, alignment, ra);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return gpa.rawResize(memory, alignment, len, ra);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return gpa.rawRemap(memory, alignment, len, ra);
    }
    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        gpa.rawFree(memory, alignment, ra);
    }
};

const Phase = enum { queued, popped, attributed, taken, retained, latched };

fn readByte(fd: c_int) !u8 {
    var event: std.c.pollfd = .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
    if (std.c.poll(@ptrCast(&event), 1, 2000) != 1) return error.Timeout;
    var byte: u8 = 0;
    if (std.c.read(fd, @ptrCast(&byte), 1) != 1) return error.PipeClosed;
    return byte;
}

fn writeByte(fd: c_int, byte: u8) !void {
    if (std.c.write(fd, @ptrCast(&byte), 1) != 1) return error.PipeClosed;
}

fn crashAt(phase: Phase) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var topic = try Topic.create(gpa, .{
        .name = "borrower-crash",
        .max_subscribers = 2,
        .block_size = 256,
        .block_count = 1,
        .ring_capacity = 4,
        .qos = .{ .history = .keep_all, .overflow = .block, .durability = if (phase == .latched) .transient_local else .@"volatile" },
    });
    defer topic.deinit();
    topic.markShared();
    var live = try topic.subscribe();
    defer live.deinit();
    var request: [2]c_int = undefined;
    var response: [2]c_int = undefined;
    if (std.c.pipe(&request) != 0) return error.PipeFailed;
    defer {
        for (request) |fd| _ = std.c.close(fd);
    }
    if (std.c.pipe(&response) != 0) return error.PipeFailed;
    defer {
        for (response) |fd| _ = std.c.close(fd);
    }
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        _ = std.c.close(request[1]);
        _ = std.c.close(response[0]);
        const fd = std.c.dup(topic.segmentFd());
        if (fd < 0) std.c._exit(1);
        const attached = Topic.attach(gpa, fd, .{}) catch std.c._exit(2);
        var dead = attached.subscribe() catch std.c._exit(3);
        writeByte(response[1], @intCast(dead.slot_index)) catch std.c._exit(4);
        _ = readByte(request[0]) catch std.c._exit(5);
        switch (phase) {
            .queued => {},
            .popped, .attributed => {
                const borrower = dead.borrower.?;
                borrower.beginTake() catch std.c._exit(6);
                const entry = dead.ring.tryPop() orelse std.c._exit(7);
                if (phase == .attributed) {
                    const block = attached.arena.validate(entry.handle) catch std.c._exit(8);
                    _ = borrower.acquire(entry.handle, block, true) catch std.c._exit(9);
                }
                // Exit without endTake: this is the actual queue/ownership
                // window, with an unfinished consumer progress guard.
            },
            .taken, .retained, .latched => {
                const sample = (if (phase == .latched) dead.takeLatched() else dead.take()) catch std.c._exit(10);
                const held = sample orelse std.c._exit(11);
                if (!std.mem.eql(u8, held.payload, "still-live")) std.c._exit(12);
                if (phase == .retained) {
                    _ = held.retain() catch std.c._exit(13);
                    _ = held.retain() catch std.c._exit(14);
                }
            },
        }
        writeByte(response[1], 42) catch std.c._exit(15);
        std.c._exit(0);
    }
    var joined = false;
    defer if (!joined) {
        _ = std.c.kill(child, .KILL);
        _ = std.c.waitpid(child, null, 0);
    };
    _ = std.c.close(request[0]);
    request[0] = -1;
    _ = std.c.close(response[1]);
    response[1] = -1;
    const dead_index = try readByte(response[0]);
    const old_generation = topic.segment.subscriberSlots()[dead_index].generation.load(.acquire);
    var publisher = topic.publisher();
    try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publishSlice("still-live"));
    var sample = (try live.take()).?;
    defer sample.release();
    var retained = try sample.retain();
    defer retained.release();
    try writeByte(request[1], 1);
    try std.testing.expectEqual(@as(u8, 42), try readByte(response[0]));
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    joined = true;
    try std.testing.expectEqual(@as(c_int, 0), status);
    try std.testing.expectError(error.Exhausted, publisher.loan());
    try std.testing.expectEqual(@as(usize, 1), topic.reapDeadSubscribers());
    try std.testing.expectEqual(@as(usize, 0), topic.reapDeadSubscribers());
    if (phase == .latched) topic.clearLatch();
    try std.testing.expectEqualStrings("still-live", sample.payload);
    try std.testing.expectEqualStrings("still-live", retained.payload);
    try std.testing.expectError(error.Exhausted, publisher.loan());
    sample.release();
    try std.testing.expectError(error.Exhausted, publisher.loan());
    retained.release();
    try std.testing.expectEqual(@as(u64, 1), topic.stats().free_blocks);
    var replacement = try topic.subscribe();
    defer replacement.deinit();
    try std.testing.expectEqual(@as(u32, dead_index), replacement.slot_index);
    try std.testing.expect(replacement.slot_generation != old_generation);
    var next = try publisher.loan();
    defer publisher.cancel(&next);
}

test "borrower: fork death recovers queued data without touching live views" {
    try crashAt(.queued);
}
test "borrower: fork death after pop recovers its attributed queue reference" {
    try crashAt(.popped);
}
test "borrower: fork death after ownership CAS recovers its held reference" {
    try crashAt(.attributed);
}
test "borrower: fork death recovers a taken sample" {
    try crashAt(.taken);
}
test "borrower: fork death recovers all retained views canonically" {
    try crashAt(.retained);
}

test "borrower: fork death recovers queued and latched references together" {
    try crashAt(.latched);
}

test "borrower: detach delays slot reuse until the last held view" {
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2, .block_count = 2 });
    defer topic.deinit();
    var a = try topic.subscribe();
    defer a.deinit();
    var b = try topic.subscribe();
    defer b.deinit();
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("held");
    var received = (try a.take()).?;
    defer received.release();
    var retained = try received.retain();
    defer retained.release();
    const old_index = a.slot_index;
    const generation = a.slot_generation;
    a.deinit();
    try std.testing.expectEqual(abi.subscriber_retired, topic.segment.subscriberSlots()[old_index].state.load(.acquire));
    try std.testing.expectError(error.TooManySubscribers, topic.subscribe());
    received.release();
    try std.testing.expectError(error.TooManySubscribers, topic.subscribe());
    retained.release();
    var replacement = try topic.subscribe();
    defer replacement.deinit();
    try std.testing.expectEqual(old_index, replacement.slot_index);
    try std.testing.expect(replacement.slot_generation != generation);
}

test "borrower: stale-owner reclaim preserves live subscriber data" {
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2, .block_count = 2 });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("protected");
    var received = (try subscriber.take()).?;
    defer received.release();
    topic.markStale();
    try std.testing.expectError(error.BorrowersAlive, topic.reclaim(false));
    try std.testing.expectError(error.BorrowersAlive, topic.reclaim(true));
    try std.testing.expectEqualStrings("protected", received.payload);
    received.release();
    subscriber.deinit();
    try topic.reclaim(false);
}

test "borrower: queued eviction preserves a held latched view" {
    var topic = try Topic.create(gpa, .{
        .max_subscribers = 2,
        .block_count = 8,
        .ring_capacity = 2,
        .subscriber_overflow = .drop_oldest,
        .qos = .{ .durability = .transient_local },
    });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("retained-old");
    var latched = (try subscriber.takeLatched()).?;
    defer latched.release();
    var retained = try latched.retain();
    defer retained.release();
    _ = try publisher.publishSlice("new-one");
    _ = try publisher.publishSlice("new-two");
    try std.testing.expectEqualStrings("retained-old", latched.payload);
    latched.release();
    try std.testing.expectEqualStrings("retained-old", retained.payload);
    retained.release();
    try std.testing.expectEqual(@as(u64, 6), topic.stats().free_blocks);
}

test "borrower: inline batch entries keep separate payload storage" {
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2, .inline_max_bytes = 32 });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    try std.testing.expectEqual(@as(usize, 2), try publisher.publishSliceBatch(&.{ "first", "second" }));
    var received: [2]topic_mod.Received = undefined;
    const count = try subscriber.takeBatch(&received);
    defer topic_mod.Received.releaseBatch(received[0..count]);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("first", received[0].payload);
    try std.testing.expectEqualStrings("second", received[1].payload);
}

test "borrower: death during the initial claim CAS is reclaimable" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2 });
    defer topic.deinit();
    var live = try topic.subscribe();
    defer live.deinit();
    var pipe: [2]c_int = undefined;
    if (std.c.pipe(&pipe) != 0) return error.PipeFailed;
    defer {
        for (pipe) |fd| _ = std.c.close(fd);
    }
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        const slot = &topic.segment.subscriberSlots()[1];
        if (slot.state.cmpxchgStrong(abi.subscriber_free, abi.claimingState(platform.pid()), .acq_rel, .acquire) != null) std.c._exit(1);
        writeByte(pipe[1], 42) catch std.c._exit(2);
        std.c._exit(0);
    }
    defer _ = std.c.waitpid(child, null, 0);
    try std.testing.expectEqual(@as(u8, 42), try readByte(pipe[0]));
    const pidfd = std.os.linux.pidfd_open(@intCast(child), 0);
    if (std.os.linux.errno(pidfd) != .SUCCESS) return error.SkipZigTest;
    const fd: c_int = @intCast(pidfd);
    defer _ = std.c.close(fd);
    var event: std.c.pollfd = .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(@ptrCast(&event), 1, 2000));
    const slot = &topic.segment.subscriberSlots()[1];
    try std.testing.expectEqual(@as(u32, 0), slot.pid);
    try std.testing.expectEqual(@as(u64, 0), slot.last_seen_ns.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), topic.reapDeadSubscribers());
    try std.testing.expectEqual(@as(u32, 1), topic.header.subscriber_count.load(.acquire));
    var replacement = try topic.subscribe();
    defer replacement.deinit();
    try std.testing.expectEqual(@as(u32, 1), replacement.slot_index);
}

test "borrower: concurrent last release and latched acquisition remain valid" {
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2, .qos = .{ .durability = .transient_local } });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("stable");
    const Worker = struct {
        fn run(endpoint: *topic_mod.Subscriber, failed: *std.atomic.Value(bool)) void {
            for (0..1000) |_| {
                var view = (endpoint.takeLatched() catch {
                    failed.store(true, .release);
                    return;
                }) orelse {
                    failed.store(true, .release);
                    return;
                };
                if (!std.mem.eql(u8, view.payload, "stable")) failed.store(true, .release);
                view.release();
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    const a = try std.Thread.spawn(.{}, Worker.run, .{ &subscriber, &failed });
    const b = try std.Thread.spawn(.{}, Worker.run, .{ &subscriber, &failed });
    a.join();
    b.join();
    try std.testing.expect(!failed.load(.acquire));
    const handle = topic.latchedHandle().?;
    const block = try topic.arena.validate(handle);
    const refs = @import("allocator.zig").Arena.references(block);
    try std.testing.expect(!refs.hasOwner(subscriber.slot_index));
}

test "borrower: loan batch publish take retain and release allocate nothing" {
    var counter: Counter = .{};
    var topic = try Topic.create(counter.allocator(), .{
        .max_subscribers = 2,
        .block_count = 8,
        .ring_capacity = 8,
        .spsc = true,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    var a = try topic.subscribe();
    defer a.deinit();
    var b = try topic.subscribe();
    defer b.deinit();
    var publisher = topic.publisher();
    counter.calls = 0;
    for (0..32) |_| {
        var loans: [4]topic_mod.Loan = undefined;
        const count = try publisher.loanBatchSized(&loans, 4);
        try std.testing.expectEqual(@as(usize, 4), count);
        for (loans[0..count]) |*loan| @memcpy(loan.payload[0..4], "zero");
        try std.testing.expectEqual(count, try publisher.publishBatchTrusted(loans[0..count]));
        for ([_]*topic_mod.Subscriber{ &a, &b }) |subscriber| {
            var samples: [4]topic_mod.Received = undefined;
            const taken = try subscriber.takeBatch(&samples);
            try std.testing.expectEqual(count, taken);
            var retained = try samples[0].retain();
            topic_mod.Received.releaseBatch(samples[0..taken]);
            try std.testing.expectEqualStrings("zero", retained.payload);
            retained.release();
        }
    }
    try std.testing.expectEqual(@as(usize, 0), counter.calls);
    try std.testing.expectEqual(@as(u64, 8), topic.stats().free_blocks);
}

test "borrower: malformed and stale handles cannot modify live ownership" {
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2 });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("valid");
    var received = (try subscriber.take()).?;
    defer received.release();
    const borrower = subscriber.borrower.?;
    var bad = received.handle;
    bad.offset = 0;
    try std.testing.expectError(error.InvalidState, borrower.acquire(bad, received.block.?, false));
    bad = received.handle;
    bad.length = topic.arena.payloadCapacity() + 1;
    try std.testing.expectError(error.InvalidState, borrower.acquire(bad, received.block.?, false));
    bad = received.handle;
    bad.segment_id +%= 1;
    try std.testing.expectError(error.InvalidState, borrower.acquire(bad, received.block.?, false));
    bad = received.handle;
    bad.generation +%= 1;
    try std.testing.expectError(error.StaleHandle, borrower.acquire(bad, received.block.?, false));
    try std.testing.expectEqualStrings("valid", received.payload);
}

fn fdCount() !usize {
    const directory = std.c.opendir("/proc/self/fd") orelse return error.OpenFailed;
    defer _ = std.c.closedir(directory);
    var count: usize = 0;
    while (std.c.readdir(directory)) |entry| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
        if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) count += 1;
    }
    return count;
}

test "borrower: pidfd probes do not leak descriptors" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const before = try fdCount();
    const pid = platform.pid();
    for (0..128) |_| try std.testing.expect(platform.processAlive(pid));
    try std.testing.expectEqual(before, try fdCount());
}

test "borrower: death after final reference clear returns its free-list block" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2, .block_count = 2, .ring_capacity = 4 });
    defer topic.deinit();
    var live = try topic.subscribe();
    defer live.deinit();
    var command: [2]c_int = undefined;
    var response: [2]c_int = undefined;
    if (std.c.pipe(&command) != 0) return error.PipeFailed;
    defer {
        for (command) |fd| _ = std.c.close(fd);
    }
    if (std.c.pipe(&response) != 0) return error.PipeFailed;
    defer {
        for (response) |fd| _ = std.c.close(fd);
    }
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        const fd = std.c.dup(topic.segmentFd());
        if (fd < 0) std.c._exit(1);
        const attached = Topic.attach(gpa, fd, .{}) catch std.c._exit(2);
        var borrower = attached.subscribe() catch std.c._exit(3);
        writeByte(response[1], 42) catch std.c._exit(4);
        _ = readByte(command[0]) catch std.c._exit(5);
        const sample = (borrower.take() catch std.c._exit(6)) orelse std.c._exit(7);
        _ = @import("operation.zig").enter(&attached.segment) catch std.c._exit(8);
        const last = @import("allocator.zig").Arena.references(sample.block.?).releaseOwner(borrower.slot_index) catch std.c._exit(8);
        if (!last) std.c._exit(9);
        // Exact release prefix: the canonical word changed, but recycleBlock
        // has not run yet. Exit without returning the block to the free list.
        writeByte(response[1], 43) catch std.c._exit(10);
        std.c._exit(0);
    }
    var joined = false;
    defer if (!joined) {
        _ = std.c.kill(child, .KILL);
        _ = std.c.waitpid(child, null, 0);
    };
    try std.testing.expectEqual(@as(u8, 42), try readByte(response[0]));
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("released");
    var first = (try live.take()).?;
    first.release();
    _ = try publisher.publishSlice("alive");
    var retained = (try live.take()).?;
    defer retained.release();
    try writeByte(command[1], 1);
    try std.testing.expectEqual(@as(u8, 43), try readByte(response[0]));
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    joined = true;
    try std.testing.expectEqual(@as(c_int, 0), status);
    _ = topic.reapDeadSubscribers();
    try std.testing.expectEqualStrings("alive", retained.payload);
    try std.testing.expectEqual(@as(u64, 1), topic.stats().free_blocks);
    var recovered = try publisher.loan();
    defer publisher.cancel(&recovered);
}

test "borrower: death during maintenance is recovered before allocation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2, .block_count = 2 });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("alive");
    var view = (try subscriber.take()).?;
    defer view.release();
    var pipe: [2]c_int = undefined;
    if (std.c.pipe(&pipe) != 0) return error.PipeFailed;
    defer {
        for (pipe) |fd| _ = std.c.close(fd);
    }
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        const fd = std.c.dup(topic.segmentFd());
        if (fd < 0) std.c._exit(1);
        const attached = Topic.attach(gpa, fd, .{}) catch std.c._exit(2);
        _ = @import("operation.zig").maintenance(&attached.segment) catch std.c._exit(3);
        // Leave a partial maintenance result and its gate behind.
        attached.header.free_head.store(0, .release);
        writeByte(pipe[1], 42) catch std.c._exit(4);
        std.c._exit(0);
    }
    try std.testing.expectEqual(@as(u8, 42), try readByte(pipe[0]));
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status);
    var recovered = try publisher.loan();
    defer publisher.cancel(&recovered);
    try std.testing.expectEqualStrings("alive", view.payload);
    try std.testing.expectEqual(@as(u64, 0), topic.header.recovery_gate.load(.acquire));
}

test "borrower: dead retention lock cannot wedge a live reader" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2, .qos = .{ .durability = .transient_local } });
    defer topic.deinit();
    var subscriber = try topic.subscribe();
    defer subscriber.deinit();
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("held");
    var held = (try subscriber.takeLatched()).?;
    defer held.release();
    var pipe: [2]c_int = undefined;
    if (std.c.pipe(&pipe) != 0) return error.PipeFailed;
    defer {
        for (pipe) |fd| _ = std.c.close(fd);
    }
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        const fd = std.c.dup(topic.segmentFd());
        if (fd < 0) std.c._exit(1);
        const attached = Topic.attach(gpa, fd, .{}) catch std.c._exit(2);
        _ = @import("operation.zig").enter(&attached.segment) catch std.c._exit(3);
        attached.lockRetention();
        writeByte(pipe[1], 42) catch std.c._exit(4);
        std.c._exit(0);
    }
    try std.testing.expectEqual(@as(u8, 42), try readByte(pipe[0]));
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status);
    try std.testing.expect((try subscriber.takeLatched()) == null);
    try std.testing.expectEqualStrings("held", held.payload);
    try std.testing.expect(topic.header.flags & abi.Flags.stale != 0);
}

test "borrower: maintenance waits for a live final release" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var topic = try Topic.create(gpa, .{ .max_subscribers = 2, .block_count = 2, .ring_capacity = 4 });
    defer topic.deinit();
    var live = try topic.subscribe();
    defer live.deinit();
    var command: [2]c_int = undefined;
    var response: [2]c_int = undefined;
    if (std.c.pipe(&command) != 0) return error.PipeFailed;
    defer {
        for (command) |fd| _ = std.c.close(fd);
    }
    if (std.c.pipe(&response) != 0) return error.PipeFailed;
    defer {
        for (response) |fd| _ = std.c.close(fd);
    }
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        const fd = std.c.dup(topic.segmentFd());
        if (fd < 0) std.c._exit(1);
        const attached = Topic.attach(gpa, fd, .{}) catch std.c._exit(2);
        var borrower = attached.subscribe() catch std.c._exit(3);
        writeByte(response[1], 42) catch std.c._exit(4);
        _ = readByte(command[0]) catch std.c._exit(5);
        const sample = (borrower.take() catch std.c._exit(6)) orelse std.c._exit(7);
        var scope = @import("operation.zig").enter(&attached.segment) catch std.c._exit(8);
        if (!(@import("allocator.zig").Arena.references(sample.block.?).releaseOwner(borrower.slot_index) catch false)) std.c._exit(9);
        writeByte(response[1], 43) catch std.c._exit(10);
        _ = readByte(command[0]) catch std.c._exit(11);
        attached.arena.recycleBlock(sample.block.?, sample.handle) catch std.c._exit(12);
        scope.deinit();
        writeByte(response[1], 44) catch std.c._exit(13);
        _ = readByte(command[0]) catch std.c._exit(14);
        std.c._exit(0);
    }
    var joined = false;
    defer if (!joined) {
        _ = std.c.kill(child, .KILL);
        _ = std.c.waitpid(child, null, 0);
    };
    try std.testing.expectEqual(@as(u8, 42), try readByte(response[0]));
    var publisher = topic.publisher();
    _ = try publisher.publishSlice("releasing");
    var first = (try live.take()).?;
    first.release();
    _ = try publisher.publishSlice("alive");
    var retained = (try live.take()).?;
    defer retained.release();
    try writeByte(command[1], 1);
    try std.testing.expectEqual(@as(u8, 43), try readByte(response[0]));
    const Reap = struct {
        fn run(value: *Topic, result: *std.atomic.Value(usize)) void {
            result.store(value.reapDeadSubscribers(), .release);
        }
    };
    var result: std.atomic.Value(usize) = .init(std.math.maxInt(usize));
    const thread = try std.Thread.spawn(.{}, Reap.run, .{ topic, &result });
    const deadline = platform.monotonicNanos() + 2 * std.time.ns_per_s;
    while (topic.header.recovery_gate.load(.acquire) == 0 and platform.monotonicNanos() < deadline) std.atomic.spinLoopHint();
    const excluded = topic.header.recovery_gate.load(.acquire) != 0;
    try writeByte(command[1], 2);
    thread.join();
    try std.testing.expect(excluded);
    try std.testing.expectEqual(@as(usize, 0), result.load(.acquire));
    try std.testing.expectEqual(@as(u8, 44), try readByte(response[0]));
    var reusable = try publisher.loan();
    defer publisher.cancel(&reusable);
    try std.testing.expectEqualStrings("alive", retained.payload);
    try writeByte(command[1], 3);
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    joined = true;
    try std.testing.expectEqual(@as(c_int, 0), status);
    _ = topic.reapDeadSubscribers();
}
