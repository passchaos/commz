//! Outstanding writer loans must keep their original IPC generation/layout.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;
const gpa = std.testing.allocator;

test "generation switch preserves an outstanding writer loan and falls back correctly" {
    try outstandingLoan(true);
}

test "generation switch preserves a default-mode loan before replacement is enabled" {
    try outstandingLoan(false);
}

fn outstandingLoan(comptime growth_initially: bool) !void {
    const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-loan-generation-{d}-{d}", .{ std.os.linux.getpid(), @intFromBool(growth_initially) });
    defer gpa.free(dir);
    defer {
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        std.Io.Dir.cwd().deleteTree(threaded.io(), dir) catch {};
    }
    const config: ddsz.ParticipantConfig = .{
        .domain_id = 170,
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_grow = growth_initially,
        .local_ipc_max_payload = 1024,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
    };
    var sender = try ddsz.Participant.init(gpa, config);
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(gpa, config);
    defer receiver.deinit();
    const writer = try sender.createWriter("generation/loan", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try receiver.createReader("generation/loan", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const matching = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < matching) {
        try sender.step(1);
        try receiver.step(1);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expect(writer.matchedCount() > 0 and reader.matchedCount() > 0);
    var old = try writer.loan(&.{}, 4);
    defer old.discard();
    try std.testing.expect(old.bus != null);
    const original_topic = old.bus.?.sample.topic;
    try std.testing.expect(original_topic.direct);
    @memcpy(old.payload, "old!");
    const large = try gpa.alloc(u8, 2 * 1024 * 1024);
    defer gpa.free(large);
    @memset(large, 0x5a);
    // Replacement may become necessary after an ordinary loan was issued.
    sender.local_bus.?.grow = true;
    receiver.local_bus.?.grow = true;
    // Batch fitting requests growth before trying to allocate from the old
    // direct block, which is still exclusively loaned to `old`.
    try writer.writeBatch(&.{large});
    const retired = sender.local_bus.?.memoryStats().retired_generations;
    // The old implementation already unmapped this loan. Avoid touching its
    // freed topic during failure cleanup, while still requiring the lease.
    if (retired == 0) old.done = true;
    try std.testing.expect(retired >= 1);
    var received_large = false;
    const delivery = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (!received_large and types.monotonicNanos() < delivery) {
        try sender.step(1);
        try receiver.step(1);
        if (reader.take(gpa)) |sample| {
            defer gpa.free(sample.payload);
            try std.testing.expectEqualSlices(u8, large, sample.payload);
            received_large = true;
        }
    }
    try std.testing.expect(received_large);
    try std.testing.expect(old.bus.?.sample.topic == original_topic);
    try std.testing.expectEqualStrings("old!", old.payload);
    // Let the new subscription announcement reach the writer before the old
    // loan is published. Neither routing nor envelope layout may use it.
    const announce = types.monotonicNanos() + 200 * std.time.ns_per_ms;
    while (types.monotonicNanos() < announce) {
        try sender.step(1);
        try receiver.step(1);
    }
    try std.testing.expect(sender.local_bus.?.memoryStats().retired_generations >= 1);
    try old.publish(4);
    sender.local_bus.?.tick();
    try std.testing.expectEqual(@as(usize, 0), sender.local_bus.?.memoryStats().retired_generations);
    const last = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (types.monotonicNanos() < last) {
        try sender.step(1);
        try receiver.step(1);
        if (reader.take(gpa)) |sample| {
            defer gpa.free(sample.payload);
            try std.testing.expectEqualStrings("old!", sample.payload);
            return;
        }
    }
    return error.Timeout;
}

fn generationMatch(sender: *ddsz.Participant, receiver: *ddsz.Participant, writer: *ddsz.dds.participant.LocalWriter, reader: *ddsz.dds.participant.LocalReader) !void {
    const until = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < until) {
        try sender.step(1);
        try receiver.step(1);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) return;
    }
    return error.MatchTimeout;
}

fn heldGeneration(lean: bool, hint: u32) !void {
    const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-held-generation-{d}-{d}-{d}", .{ std.os.linux.getpid(), @intFromBool(lean), hint });
    defer gpa.free(dir);
    defer {
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        std.Io.Dir.cwd().deleteTree(threaded.io(), dir) catch {};
    }
    const config: ddsz.ParticipantConfig = .{
        .domain_id = 171,
        .local_ipc = true,
        .local_ipc_lean = lean,
        .local_ipc_grow = true,
        .local_ipc_zero_copy_threshold = 0,
        .local_ipc_max_payload = hint,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
    };
    var sender = try ddsz.Participant.init(gpa, config);
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(gpa, config);
    defer receiver.deinit();
    const reliability: ddsz.dds.qos.Reliability = .{ .kind = .best_effort };
    const writer = try sender.createWriter("generation/held", "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try receiver.createReader("generation/held", "Raw", .{ .qos = .{ .reliability = reliability } });
    try generationMatch(&sender, &receiver, writer, reader);
    var initial = try writer.loan(&.{}, 4);
    try std.testing.expect(initial.bus != null);
    try std.testing.expectEqual(lean and hint < 1280 * 1024, initial.bus.?.sample.topic.direct);
    try std.testing.expectEqual(!lean, initial.bus.?.sample.topic.fanout);
    @memcpy(initial.payload, "stay");
    try initial.publish(4);
    var held = try reader.takeLoan(gpa, 1);
    defer reader.returnLoan(&held, gpa);
    try std.testing.expectEqual(@as(usize, 1), held.samples.len);
    try std.testing.expectEqualStrings("stay", held.samples[0].payload);
    const large = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(large);
    @memset(large, 0x6b);
    try writer.writeBatch(&.{large});
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var got_large = false;
    while (types.monotonicNanos() < deadline) {
        try sender.step(1);
        try receiver.step(1);
        if (reader.take(gpa)) |sample| {
            defer gpa.free(sample.payload);
            try std.testing.expectEqualSlices(u8, large, sample.payload);
            got_large = true;
            break;
        }
    }
    try std.testing.expect(got_large);
    const held_stats = receiver.local_bus.?.memoryStats();
    try std.testing.expectEqual(@as(usize, 1), held_stats.retired_generations);
    try std.testing.expect(held_stats.mapped_bytes <= held_stats.limit);
    try std.testing.expectEqualStrings("stay", held.samples[0].payload);
    const bus = receiver.local_bus.?;
    const Sweeper = struct {
        bus: @TypeOf(bus),
        ready: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.ready.store(true, .release);
            while (!self.stop.load(.acquire)) {
                self.bus.tick();
                if (self.bus.memoryStats().retired_generations == 0) {
                    self.done.store(true, .release);
                    return;
                }
                std.atomic.spinLoopHint();
            }
        }
    };
    var sweeper = Sweeper{ .bus = bus };
    const worker = try std.Thread.spawn(.{}, Sweeper.run, .{&sweeper});
    defer {
        sweeper.stop.store(true, .release);
        worker.join();
    }
    const reclaim_deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (!sweeper.ready.load(.acquire) and types.monotonicNanos() < reclaim_deadline) std.atomic.spinLoopHint();
    try std.testing.expect(sweeper.ready.load(.acquire));
    reader.returnLoan(&held, gpa);
    while (!sweeper.done.load(.acquire) and types.monotonicNanos() < reclaim_deadline) std.atomic.spinLoopHint();
    try std.testing.expect(sweeper.done.load(.acquire));
    const released_stats = receiver.local_bus.?.memoryStats();
    try std.testing.expectEqual(@as(usize, 0), released_stats.retired_generations);
    try std.testing.expect(released_stats.mapped_bytes < held_stats.mapped_bytes);
    try std.testing.expect(released_stats.peak_bytes <= released_stats.limit);
}

test "generation retirement preserves held direct flat and fanout views" {
    try heldGeneration(true, 1024);
    try heldGeneration(true, 2 * 1024 * 1024);
    try heldGeneration(false, 1024);
}

test "generation budgets reject growth and preserve RTPS delivery" {
    for ([_]bool{ true, false }) |total_limit| {
        const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-budget-generation-{d}-{d}", .{ std.os.linux.getpid(), @intFromBool(total_limit) });
        defer gpa.free(dir);
        defer {
            var threaded: std.Io.Threaded = .init(gpa, .{});
            defer threaded.deinit();
            std.Io.Dir.cwd().deleteTree(threaded.io(), dir) catch {};
        }
        const config: ddsz.ParticipantConfig = .{
            .domain_id = 172,
            .local_ipc = true,
            .local_ipc_lean = true,
            .local_ipc_grow = true,
            .local_ipc_max_payload = 1024,
            .local_ipc_block_budget = if (total_limit) 128 * 1024 else 8 * 1024,
            .local_ipc_total_budget = if (total_limit) 48 * 1024 else 2 * 1024 * 1024,
            .local_ipc_registry_dir = dir,
            .announce_interval_ms = 100,
        };
        var sender = try ddsz.Participant.init(gpa, config);
        defer sender.deinit();
        var receiver = try ddsz.Participant.init(gpa, config);
        defer receiver.deinit();
        const reliability: ddsz.dds.qos.Reliability = .{ .kind = .best_effort };
        const writer = try sender.createWriter("generation/budget", "Raw", .{ .qos = .{ .reliability = reliability } });
        const reader = try receiver.createReader("generation/budget", "Raw", .{ .qos = .{ .reliability = reliability } });
        try generationMatch(&sender, &receiver, writer, reader);
        var probe = try writer.loan(&.{}, 4);
        try std.testing.expect(probe.bus != null);
        probe.discard();
        var payload: [16 * 1024]u8 = undefined;
        @memset(&payload, 0x78);
        try writer.writeBatch(&.{&payload});
        const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
        var got = false;
        while (types.monotonicNanos() < deadline) {
            try sender.step(1);
            try receiver.step(1);
            if (reader.take(gpa)) |sample| {
                defer gpa.free(sample.payload);
                try std.testing.expectEqualSlices(u8, &payload, sample.payload);
                got = true;
                break;
            }
        }
        try std.testing.expect(got);
        try std.testing.expectEqual(@as(u64, 0), sender.local_bus.?.published);
        const stats = sender.local_bus.?.memoryStats();
        try std.testing.expectEqual(@as(usize, 0), stats.retired_generations);
        try std.testing.expect(stats.mapped_bytes <= stats.limit and stats.peak_bytes <= stats.limit);
    }
}

test "generation topic budget allows a single large flat block" {
    const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-single-flat-budget-{d}", .{std.os.linux.getpid()});
    defer gpa.free(dir);
    defer {
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        std.Io.Dir.cwd().deleteTree(threaded.io(), dir) catch {};
    }
    const config: ddsz.ParticipantConfig = .{ .domain_id = 174, .local_ipc = true, .local_ipc_lean = true, .local_ipc_grow = true, .local_ipc_max_payload = 2 * 1024 * 1024, .local_ipc_block_budget = 3 * 1024 * 1024, .local_ipc_total_budget = 16 * 1024 * 1024, .local_ipc_registry_dir = dir, .announce_interval_ms = 100 };
    var sender = try ddsz.Participant.init(gpa, config);
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(gpa, config);
    defer receiver.deinit();
    const writer = try sender.createWriter("generation/single-flat", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try receiver.createReader("generation/single-flat", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    try generationMatch(&sender, &receiver, writer, reader);
    var loan = try writer.loan(&.{}, 4);
    defer loan.discard();
    try std.testing.expect(loan.bus != null);
    const topic = loan.bus.?.sample.topic;
    try std.testing.expect(topic.arena.flat and !topic.direct);
    try std.testing.expectEqual(@as(u64, 1), topic.header.block_count);
    try std.testing.expectEqual(@as(u64, 2), topic.header.ring_capacity);
    try std.testing.expect(topic.segment.mappedSize() <= config.local_ipc_block_budget);
    @memcpy(loan.payload, "flat");
    try loan.publish(4);
    const sample = reader.take(gpa) orelse return error.MissingSample;
    defer gpa.free(sample.payload);
    try std.testing.expectEqualStrings("flat", sample.payload);
}

test "generation loan reservation rejects overflowing sizes without losing the native block" {
    for ([_]bool{ false, true }) |grow| {
        const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-reservation-bound-{d}-{d}", .{ std.os.linux.getpid(), @intFromBool(grow) });
        defer gpa.free(dir);
        defer {
            var threaded: std.Io.Threaded = .init(gpa, .{});
            defer threaded.deinit();
            std.Io.Dir.cwd().deleteTree(threaded.io(), dir) catch {};
        }
        var participant = try ddsz.Participant.init(gpa, .{ .domain_id = 175, .local_ipc = true, .local_ipc_grow = grow, .local_ipc_max_payload = 1024, .local_ipc_registry_dir = dir });
        defer participant.deinit();
        const writer = try participant.createWriter("generation/reservation", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
        _ = try participant.createReader("generation/reservation", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
        try std.testing.expect(participant.tryLoan(writer, &.{}, std.math.maxInt(usize)) == null);
        var ordinary = participant.tryLoan(writer, &.{}, 4) orelse return error.NativeBlockLost;
        ordinary.discard();
    }
}
