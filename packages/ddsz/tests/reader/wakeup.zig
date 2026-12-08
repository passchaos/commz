const std = @import("std");
const ddsz = @import("ddsz");

fn countFds() !usize {
    const dir = std.c.opendir("/proc/self/fd") orelse return error.OpenFailed;
    defer _ = std.c.closedir(dir);
    var count: usize = 0;
    while (std.c.readdir(dir)) |item| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&item.name)));
        if (name.len != 0 and name[0] != '.') count += 1;
    }
    return count;
}

fn config(dir: []const u8, domain: u32) ddsz.ParticipantConfig {
    return .{
        .domain_id = domain,
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = 128,
        .local_ipc_total_budget = 1024 * 1024,
        .local_ipc_zero_copy_threshold = 0,
    };
}

test "local IPC wake targets retire after reader removal across repeated peers" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-wake-restart-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var sender = try ddsz.Participant.init(failing.allocator(), config(dir, 177));
    defer sender.deinit();
    const bus = sender.local_bus.?;
    const registry = bus.registry;
    defer {
        const entries = registry.list(allocator) catch &.{};
        defer allocator.free(entries);
        for (entries) |entry| _ = registry.remove(entry.nameSlice());
    }
    const name = "wakeup/restart";
    _ = try sender.createWriter(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const entry = bus.entries.get(name).?;
    const baseline = bus.memoryStats().mapped_bytes;
    const baseline_fds = try countFds();
    for (0..40) |_| {
        var receiver = try ddsz.Participant.init(allocator, config(dir, 177));
        var alive = true;
        defer if (alive) receiver.deinit();
        const reader = try receiver.createReader(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
        entry.wake_scan_ns = 0;
        bus.tick();
        try std.testing.expectEqual(@as(u32, 1), entry.wake_count.load(.acquire));
        try std.testing.expect(bus.memoryStats().mapped_bytes > baseline);
        {
            const mapped = bus.memoryStats().mapped_bytes;
            failing.fail_index = failing.alloc_index;
            failing.resize_fail_index = failing.resize_index;
            defer {
                failing.fail_index = std.math.maxInt(usize);
                failing.resize_fail_index = std.math.maxInt(usize);
            }
            entry.wake_scan_ns = 0;
            bus.tick();
            try std.testing.expectEqual(@as(u32, 1), entry.wake_count.load(.acquire));
            try std.testing.expectEqual(mapped, bus.memoryStats().mapped_bytes);
            try std.testing.expect(!failing.has_induced_failure);
        }
        receiver.destroyReader(reader);
        entry.wake_scan_ns = 0;
        bus.tick();
        try std.testing.expectEqual(@as(u32, 0), entry.wake_count.load(.acquire));
        try std.testing.expectEqual(baseline, bus.memoryStats().mapped_bytes);
        receiver.deinit();
        alive = false;
        try std.testing.expectEqual(baseline_fds, try countFds());
    }
}

test "local IPC wake crash retires dead process mappings and fan-out membership" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-wake-crash-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var options = config(dir, 175);
    options.interface_ip = .{ 127, 0, 0, 1 };
    var sender = try ddsz.Participant.init(allocator, options);
    defer sender.deinit();
    const bus = sender.local_bus.?;
    const registry = bus.registry;
    defer {
        const entries = registry.list(allocator) catch &.{};
        defer allocator.free(entries);
        for (entries) |entry| _ = registry.remove(entry.nameSlice());
    }
    const name = "wakeup/crash";
    _ = try sender.createWriter(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const entry = bus.entries.get(name).?;
    const baseline = bus.memoryStats().mapped_bytes;
    const baseline_fds = try countFds();
    var ready: [2]c_int = .{ -1, -1 };
    var quit: [2]c_int = .{ -1, -1 };
    defer for (ready) |fd| if (fd >= 0) {
        _ = std.c.close(fd);
    };
    defer for (quit) |fd| if (fd >= 0) {
        _ = std.c.close(fd);
    };
    if (std.c.pipe(&ready) != 0 or std.c.pipe(&quit) != 0) return error.PipeFailed;
    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        _ = std.c.close(ready[0]);
        _ = std.c.close(quit[1]);
        var receiver = ddsz.Participant.init(std.heap.page_allocator, options) catch std.c._exit(1);
        _ = receiver.createReader(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } }) catch std.c._exit(1);
        const signal = [_]u8{1};
        if (std.c.write(ready[1], &signal, 1) != 1) std.c._exit(1);
        var exit_signal: [1]u8 = undefined;
        _ = std.c.read(quit[0], &exit_signal, 1);
        // Exit without deinit so the parent observes a real dead owner and
        // stale filesystem registration rather than graceful detach.
        std.c._exit(0);
    }
    _ = std.c.close(ready[1]);
    ready[1] = -1;
    _ = std.c.close(quit[0]);
    quit[0] = -1;
    var waited = false;
    defer {
        if (quit[1] >= 0) {
            _ = std.c.close(quit[1]);
            quit[1] = -1;
        }
        if (!waited) {
            var status: c_int = 0;
            _ = std.c.waitpid(child, &status, 0);
        }
    }
    var pollfd = std.c.pollfd{ .fd = ready[0], .events = std.c.POLL.IN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(@ptrCast(&pollfd), 1, 3000));
    var signal: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(ready[0], &signal, 1));
    entry.wake_scan_ns = 0;
    bus.tick();
    try std.testing.expectEqual(@as(u32, 1), entry.wake_count.load(.acquire));
    const dead_name = try allocator.dupe(u8, entry.wake_targets[0].name);
    defer allocator.free(dead_name);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(quit[1], &signal, 1));
    var status: c_int = 0;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    waited = true;
    try std.testing.expectEqual(@as(c_int, 0), status);
    _ = std.c.close(ready[0]);
    ready[0] = -1;
    _ = std.c.close(quit[1]);
    quit[1] = -1;
    entry.wake_scan_ns = 0;
    bus.tick();
    try std.testing.expectEqual(@as(u32, 0), entry.wake_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), entry.topic.header.subscriber_count.load(.acquire));
    try std.testing.expectEqual(baseline, bus.memoryStats().mapped_bytes);
    try std.testing.expectEqual(baseline_fds, try countFds());
    try std.testing.expect((try registry.metadata(dead_name)) == null);
    var path_buf: [768]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/readers/{s}/{s}", .{ dir, entry.ipc_name, dead_name });
    try std.testing.expectEqual(std.c.E.NOENT, std.c.errno(std.c.access(path.ptr, 0)));
}

test "local IPC wake owned registration disappears on participant deinit" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-wake-deinit-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try ddsz.Participant.init(allocator, config(dir, 176));
    var alive = true;
    defer if (alive) participant.deinit();
    const wake_name = try allocator.dupe(u8, participant.local_bus.?.wake_name.?);
    defer allocator.free(wake_name);
    var registry = participant.local_bus.?.registry;
    registry.root = dir;
    defer {
        const entries = registry.list(allocator) catch &.{};
        defer allocator.free(entries);
        for (entries) |entry| _ = registry.remove(entry.nameSlice());
    }
    participant.deinit();
    alive = false;
    const entries = try registry.list(allocator);
    defer allocator.free(entries);
    for (entries) |entry| try std.testing.expect(!std.mem.eql(u8, entry.nameSlice(), wake_name));
}

test "local IPC wake mapping stays usable while a reader follows a new generation" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-wake-generation-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var options = config(dir, 174);
    options.interface_ip = .{ 127, 0, 0, 1 };
    options.local_ipc_grow = true;
    var sender = try ddsz.Participant.init(allocator, options);
    defer sender.deinit();
    const bus = sender.local_bus.?;
    const registry = bus.registry;
    defer {
        const entries = registry.list(allocator) catch &.{};
        defer allocator.free(entries);
        for (entries) |entry| _ = registry.remove(entry.nameSlice());
    }
    var receiver = try ddsz.Participant.init(allocator, options);
    defer receiver.deinit();
    const name = "wakeup/generation";
    const writer = try sender.createWriter(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try receiver.createReader(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const matching = ddsz.rtps.types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (ddsz.rtps.types.monotonicNanos() < matching) {
        try sender.step(1);
        try receiver.step(1);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expect(writer.matchedCount() > 0 and reader.matchedCount() > 0);
    const entry = bus.entries.get(name).?;
    entry.wake_scan_ns = 0;
    bus.tick();
    try std.testing.expectEqual(@as(u32, 1), entry.wake_count.load(.acquire));
    const wake_topic = entry.wake_targets[0].topic;
    const payload = [_]u8{0x5a} ** 4096;
    try writer.write(&payload);
    try std.testing.expect(entry.generation != 0);
    // The receiver has not progressed its old subscription yet. Its old
    // registration still needs this same wake mapping for the notice.
    entry.wake_scan_ns = 0;
    bus.tick();
    try std.testing.expectEqual(@as(u32, 1), entry.wake_count.load(.acquire));
    try std.testing.expect(entry.wake_targets[0].topic == wake_topic);
    const delivery = ddsz.rtps.types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received = false;
    while (ddsz.rtps.types.monotonicNanos() < delivery) {
        try receiver.step(1);
        try sender.step(1);
        if (reader.take(allocator)) |sample| {
            defer allocator.free(sample.payload);
            try std.testing.expectEqualSlices(u8, &payload, sample.payload);
            received = true;
            break;
        }
    }
    try std.testing.expect(received);
    // RTPS can arrive before migration. Explicitly wait for the intended
    // subscription's generation so the fixture does not depend on timing.
    const migrated = ddsz.rtps.types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (ddsz.rtps.types.monotonicNanos() < migrated) {
        try receiver.step(1);
        entry.wake_scan_ns = 0;
        bus.tick();
        if (entry.wake_targets[0].registration_generation == entry.generation) break;
    }
    try std.testing.expectEqual(@as(u32, 1), entry.wake_count.load(.acquire));
    try std.testing.expect(entry.wake_targets[0].topic == wake_topic);
    try std.testing.expectEqual(entry.generation, entry.wake_targets[0].registration_generation);
}
