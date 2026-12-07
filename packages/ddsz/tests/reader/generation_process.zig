//! Real-process generation migration while a child holds a native view.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;
const gpa = std.testing.allocator;
const large_size = 2 * 1024 * 1024;

fn sendPhase(fd: c_int, phase: u8) !void {
    var byte = phase;
    if (std.c.write(fd, @ptrCast(&byte), 1) != 1) return error.PipeFailed;
}

fn waitPhase(sender: *ddsz.Participant, fd: c_int, phase: u8) !void {
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        var event: std.c.pollfd = .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
        if (std.c.poll(@ptrCast(&event), 1, 0) > 0) {
            var byte: u8 = 0;
            if (std.c.read(fd, @ptrCast(&byte), 1) != 1) return error.ChildDisconnected;
            if (byte != phase) return error.ChildPhaseFailed;
            return;
        }
        try sender.step(1);
    }
    return error.ChildTimedOut;
}

fn childReceiver(config: ddsz.ParticipantConfig, topic: []const u8, report: c_int) !void {
    var receiver = try ddsz.Participant.init(gpa, config);
    defer receiver.deinit();
    const reader = try receiver.createReader(topic, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const match_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.matchedCount() == 0 and types.monotonicNanos() < match_deadline) try receiver.step(1);
    if (reader.matchedCount() == 0) return error.MatchTimeout;
    try sendPhase(report, 'R');
    var retained: ?ddsz.dds.reader.Loan = null;
    const first_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < first_deadline) {
        try receiver.step(1);
        var candidate = try reader.takeLoan(gpa, 1);
        if (candidate.samples.len != 0) {
            retained = candidate;
            break;
        }
        reader.returnLoan(&candidate, gpa);
    }
    var held = retained orelse return error.FirstSampleTimeout;
    defer reader.returnLoan(&held, gpa);
    try std.testing.expectEqual(@as(usize, 1), held.samples.len);
    if (held.ipc_held.len != 1 or held.ipc_held[0] == null) return error.InitialSampleNotNative;
    const original_topic = held.ipc_held[0].?.sample.topic;
    const original_id = original_topic.segmentId();
    const original_generation = original_topic.header.generation;
    try std.testing.expectEqualStrings("stay", held.samples[0].payload);
    try sendPhase(report, 'H');
    var got_large = false;
    const large_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < large_deadline) {
        try receiver.step(1);
        if (reader.take(gpa)) |sample| {
            defer gpa.free(sample.payload);
            try std.testing.expectEqual(@as(usize, large_size), sample.payload.len);
            for (sample.payload) |byte| try std.testing.expectEqual(@as(u8, 0x59), byte);
            got_large = true;
            break;
        }
    }
    try std.testing.expect(got_large);
    // RTPS fallback can complete before the native subscription migrates.
    // Observe the actual route transition while the old native pin is held.
    var migrated = false;
    while (types.monotonicNanos() < large_deadline) {
        if (receiver.local_bus.?.endpointCapability(topic, reader.guid, true)) |capability| {
            if (capability.segment_id != original_id or capability.segment_generation != original_generation) {
                migrated = true;
                break;
            }
        }
        try receiver.step(1);
    }
    if (!migrated) return error.GenerationNotMigrated;
    try std.testing.expectEqualStrings("stay", held.samples[0].payload);
    const pinned = receiver.local_bus.?.memoryStats();
    try std.testing.expectEqual(@as(usize, 1), pinned.retired_generations);
    try std.testing.expect(pinned.peak_bytes <= pinned.limit);
    reader.returnLoan(&held, gpa);
    receiver.local_bus.?.tick();
    const released = receiver.local_bus.?.memoryStats();
    try std.testing.expectEqual(@as(usize, 0), released.retired_generations);
    try std.testing.expect(released.mapped_bytes < pinned.mapped_bytes);
    try sendPhase(report, 'D');
}

test "generation migration across processes preserves and reclaims a held native view" {
    const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-process-generation-{d}", .{std.os.linux.getpid()});
    defer gpa.free(dir);
    defer {
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        std.Io.Dir.cwd().deleteTree(threaded.io(), dir) catch {};
    }
    const config: ddsz.ParticipantConfig = .{
        .domain_id = 173,
        .interface_ip = .{ 127, 0, 0, 1 },
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_grow = true,
        .local_ipc_zero_copy_threshold = 0,
        .local_ipc_max_payload = 1024,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
    };
    var sender = try ddsz.Participant.init(gpa, config);
    defer sender.deinit();
    var topic_buf: [96]u8 = undefined;
    const topic = try std.fmt.bufPrint(&topic_buf, "generation/process/{d}", .{std.os.linux.getpid()});
    const writer = try sender.createWriter(topic, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    var report: [2]c_int = undefined;
    if (std.c.pipe(&report) != 0) return error.PipeFailed;
    defer if (report[0] >= 0) {
        _ = std.c.close(report[0]);
    };
    defer if (report[1] >= 0) {
        _ = std.c.close(report[1]);
    };
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        _ = std.c.close(report[0]);
        childReceiver(config, topic, report[1]) catch |err| {
            std.debug.print("generation child failed: {s}\n", .{@errorName(err)});
            sendPhase(report[1], 'E') catch {};
            std.c._exit(1);
        };
        std.c._exit(0);
    }
    var joined = false;
    defer if (!joined) {
        // Only the child created by this test is signalled and reaped.
        _ = std.c.kill(child, .KILL);
        _ = std.c.waitpid(child, null, 0);
    };
    _ = std.c.close(report[1]);
    report[1] = -1;
    try waitPhase(&sender, report[0], 'R');
    const matched_until = types.monotonicNanos() + 2 * std.time.ns_per_s;
    var native_ready = false;
    while (types.monotonicNanos() < matched_until) {
        try sender.step(1);
        for (writer.matched.items) |peer| {
            if (peer.in_process or peer.protected) continue;
            const capability = peer.ipc_capability orelse continue;
            if (sender.local_bus.?.readerReady(writer, capability)) native_ready = true;
        }
        if (native_ready) break;
    }
    if (!native_ready) return error.NativeSubscriptionNotReady;
    var initial = try writer.loan(&.{}, 4);
    defer initial.discard();
    try std.testing.expect(initial.bus != null and initial.bus.?.sample.topic.direct);
    @memcpy(initial.payload, "stay");
    try initial.publish(4);
    try waitPhase(&sender, report[0], 'H');
    const large = try gpa.alloc(u8, large_size);
    defer gpa.free(large);
    @memset(large, 0x59);
    try writer.writeBatch(&.{large});
    try waitPhase(&sender, report[0], 'D');
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    joined = true;
    try std.testing.expectEqual(@as(c_int, 0), status);
    const stats = sender.local_bus.?.memoryStats();
    try std.testing.expect(stats.peak_bytes <= stats.limit);
}
