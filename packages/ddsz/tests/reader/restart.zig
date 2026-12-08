const std = @import("std");
const ddsz = @import("ddsz");

fn init(allocator: std.mem.Allocator, dir: []const u8, domain: u32) !ddsz.Participant {
    return ddsz.Participant.init(allocator, .{
        .domain_id = domain,
        .interface_ip = .{ 127, 0, 0, 1 },
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = 128,
        .local_ipc_zero_copy_threshold = 0,
    });
}

const reliability = ddsz.dds.qos.Reliability{ .kind = .best_effort };

fn cleanup(registry: anytype, allocator: std.mem.Allocator) void {
    const entries = registry.list(allocator) catch &.{};
    defer allocator.free(entries);
    for (entries) |entry| _ = registry.remove(entry.nameSlice());
}

fn match(a: *ddsz.Participant, b: *ddsz.Participant, writer: *ddsz.dds.participant.LocalWriter, reader: *ddsz.dds.participant.LocalReader) !void {
    const deadline = ddsz.rtps.types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        try a.step(1);
        try b.step(1);
        var found = false;
        for (writer.matched.items) |peer| if (peer.guid.eql(reader.guid)) {
            found = true;
            break;
        };
        if (found and reader.matchedCount() != 0) return;
    }
    return error.MatchTimeout;
}

test "local IPC restart retains an outstanding producer loan across reader recreation" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-loan-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, 173);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    const registry = bus.registry;
    defer {
        const entries = registry.list(allocator) catch &.{};
        defer allocator.free(entries);
        for (entries) |entry| _ = registry.remove(entry.nameSlice());
    }
    const name = "restart/producer";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var old = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer old.discard();
    @memcpy(old.payload[0..4], "old!");
    const original = old.bus.?.sample.topic;
    participant.destroyReader(reader);
    try participant.step(0);
    const replacement = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var next = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingReplacementLoan;
    defer next.discard();
    try std.testing.expect(next.bus.?.sample.topic != original);
    try std.testing.expect(bus.memoryStats().retired_generations >= 1);
    try std.testing.expectEqualStrings("old!", old.payload);
    try old.publish(4);
    bus.tick();
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
    const received = replacement.take(allocator) orelse return error.NoSample;
    defer allocator.free(received.payload);
    try std.testing.expectEqualStrings("old!", received.payload);
    @memcpy(next.payload[0..4], "next");
    try next.publish(4);
    var view = replacement.takeBorrowed() orelse return error.MissingNativeView;
    defer view.release();
    try std.testing.expectEqualStrings("next", view.payload);
}

test "local IPC restart preserves an old native view across reader recreation" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-view-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, 172);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    const registry = bus.registry;
    defer {
        const entries = registry.list(allocator) catch &.{};
        defer allocator.free(entries);
        for (entries) |entry| _ = registry.remove(entry.nameSlice());
    }
    const name = "restart/view";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var loan = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer loan.discard();
    @memcpy(loan.payload[0..4], "live");
    try loan.publish(4);
    var held = reader.takeBorrowed() orelse return error.MissingNativeView;
    defer held.release();
    const original = held.received.topic;
    participant.destroyReader(reader);
    try participant.step(0);
    const replacement = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var next = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingReplacementLoan;
    defer next.discard();
    try std.testing.expect(next.bus.?.sample.topic != original);
    @memcpy(next.payload[0..4], "next");
    try next.publish(4);
    var current = replacement.takeBorrowed() orelse return error.MissingReplacementView;
    current.release();
    bus.tick();
    try std.testing.expect(bus.memoryStats().retired_generations >= 1);
    try std.testing.expectEqualStrings("live", held.payload);
    held.release();
    bus.tick();
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
}

test "local IPC restart bounds repeated native reader recreation" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-repeat-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, 171);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "restart/repeated";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const original = bus.entries.get(name).?.topic;
    const mapping_size = original.segment.mappedSize();
    const ring_capacity = original.header.ring_capacity;
    for (0..32) |index| {
        const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
        try std.testing.expectEqual(mapping_size, bus.entries.get(name).?.topic.segment.mappedSize());
        try std.testing.expectEqual(ring_capacity, bus.entries.get(name).?.topic.header.ring_capacity);
        var loan = participant.tryLoan(writer, &.{}, 4) orelse {
            const entry = bus.entries.get(name).?;
            std.debug.print("repeat failure index={d} gen={d} degraded={} requested={d} slots={d} flags={x} queued={d} leases={d} borrowers={d} writers={d} matched={d}\n", .{ index, entry.generation, entry.degraded, entry.readers.items.len, entry.reader_slots.items.len, entry.topic.header.flags, entry.topic.stats().queued, entry.lease.references, entry.topic.borrower_count.load(.acquire), entry.writer_count, writer.matchedCount() });
            return error.MissingNativeLoan;
        };
        defer loan.discard();
        std.mem.writeInt(u32, loan.payload[0..4], @intCast(index), .little);
        try loan.publish(4);
        var view = reader.takeBorrowed() orelse return error.MissingNativeView;
        try std.testing.expectEqual(@as(u32, @intCast(index)), std.mem.readInt(u32, view.payload[0..4], .little));
        view.release();
        participant.destroyReader(reader);
        try participant.step(0);
        const stats = bus.memoryStats();
        try std.testing.expectEqual(@as(usize, 0), stats.retired_generations);
        try std.testing.expect(stats.mapped_bytes <= stats.limit and stats.peak_bytes <= stats.limit);
    }
}

test "local IPC restart keeps RTPS fallback when overlap budget is unavailable" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-budget-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, 169);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "restart/budget";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var old = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer old.discard();
    @memcpy(old.payload[0..4], "held");
    const original_limit = bus.budget.limit;
    bus.budget.limit = bus.memoryStats().mapped_bytes;
    participant.destroyReader(reader);
    try participant.step(0);
    const replacement = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    try std.testing.expect(participant.tryLoan(writer, &.{}, 4) == null);
    try writer.write("copy");
    const sample = replacement.take(allocator) orelse return error.NoFallback;
    defer allocator.free(sample.payload);
    try std.testing.expectEqualStrings("copy", sample.payload);
    try std.testing.expectEqualStrings("held", old.payload);
    bus.budget.limit = original_limit;
    bus.tick();
    var next = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingRestoredLoan;
    defer next.discard();
    try std.testing.expect(next.bus.?.sample.topic != old.bus.?.sample.topic);
    old.discard();
    bus.tick();
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
}

test "local IPC restart follows a receiver generation across participants" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-peers-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var sender = try init(allocator, dir, 168);
    defer sender.deinit();
    defer cleanup(sender.local_bus.?.registry, allocator);
    var receiver = try init(allocator, dir, 168);
    defer receiver.deinit();
    const name = "restart/peers";
    const writer = try sender.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try receiver.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    try match(&sender, &receiver, writer, reader);
    var old = sender.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer old.discard();
    @memcpy(old.payload[0..4], "old!");
    const original = old.bus.?.sample.topic;
    receiver.destroyReader(reader);
    try receiver.step(0);
    const replacement = try receiver.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    try match(&sender, &receiver, writer, replacement);
    var next = sender.tryLoan(writer, &.{}, 4) orelse return error.MissingReplacementLoan;
    defer next.discard();
    try std.testing.expect(next.bus.?.sample.topic != original);
    try std.testing.expectEqualStrings("old!", old.payload);
    try old.publish(4);
    const deadline = ddsz.rtps.types.monotonicNanos() + 3 * std.time.ns_per_s;
    var delivered = false;
    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        try sender.step(1);
        try receiver.step(1);
        if (replacement.take(allocator)) |sample| {
            defer allocator.free(sample.payload);
            try std.testing.expectEqualStrings("old!", sample.payload);
            delivered = true;
            break;
        }
    }
    try std.testing.expect(delivered);
    sender.local_bus.?.tick();
    try std.testing.expectEqual(@as(usize, 0), sender.local_bus.?.memoryStats().retired_generations);
    @memcpy(next.payload[0..4], "next");
    try next.publish(4);
    var view = replacement.takeBorrowed() orelse return error.MissingReplacementView;
    defer view.release();
    try std.testing.expectEqualStrings("next", view.payload);
}

test "local IPC restart recovers after an extra writer leaves" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-writers-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, 167);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "restart/writers";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    bus.registerReader(reader);
    try std.testing.expectEqual(@as(usize, 1), bus.entries.get(name).?.readers.items.len);
    var initial = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer initial.discard();
    @memcpy(initial.payload[0..4], "held");
    try initial.publish(4);
    var held = reader.takeBorrowed() orelse return error.MissingNativeView;
    defer held.release();
    const extra = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    try std.testing.expect(participant.tryLoan(writer, &.{}, 4) == null);
    participant.destroyWriter(extra);
    try participant.step(0);
    var next = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingRestoredLoan;
    defer next.discard();
    @memcpy(next.payload[0..4], "next");
    try next.publish(4);
    var current = try reader.takeLoan(allocator, 1);
    defer current.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), current.samples.len);
    try std.testing.expect(current.ipc_held.len != 0 and current.ipc_held[0] != null);
    try std.testing.expectEqualStrings("next", current.samples[0].payload);
    current.deinit(allocator);
    try std.testing.expectEqualStrings("held", held.payload);
    held.release();
    bus.tick();
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
}

test "local IPC restart recovers after an extra requested reader leaves" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-readers-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, 166);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "restart/readers";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var initial = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer initial.discard();
    @memcpy(initial.payload[0..4], "held");
    try initial.publish(4);
    var held = reader.takeBorrowed() orelse return error.MissingNativeView;
    defer held.release();
    const original = held.received.topic;
    const extra = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    try std.testing.expect(participant.tryLoan(writer, &.{}, 4) == null);
    try std.testing.expectEqual(@as(usize, 2), bus.entries.get(name).?.readers.items.len);
    participant.destroyReader(extra);
    try participant.step(0);
    var next = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingRestoredLoan;
    defer next.discard();
    try std.testing.expect(next.bus.?.sample.topic != original);
    @memcpy(next.payload[0..4], "next");
    try next.publish(4);
    var current = try reader.takeLoan(allocator, 1);
    defer current.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), current.samples.len);
    try std.testing.expect(current.ipc_held.len != 0 and current.ipc_held[0] != null);
    try std.testing.expectEqualStrings("next", current.samples[0].payload);
    current.deinit(allocator);
    try std.testing.expectEqualStrings("held", held.payload);
    held.release();
    bus.tick();
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
}

test "local IPC restart rolls back an unpublished replacement" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-transaction-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, 165);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "restart/transaction";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var old = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer old.discard();
    @memcpy(old.payload[0..4], "held");
    const entry = bus.entries.get(name).?;
    const original = entry.topic;
    const mapped = bus.memoryStats().mapped_bytes;
    // A directory at the pointer's destination forces atomic rename to fail
    // after the new lease and subscriptions have been fully prepared.
    const pointer = try std.fmt.allocPrint(allocator, "{s}/{s}.cur", .{ dir, entry.base_ipc_name });
    defer allocator.free(pointer);
    std.Io.Dir.cwd().deleteFile(std.testing.io, pointer) catch {};
    try std.Io.Dir.cwd().createDir(std.testing.io, pointer, .default_dir);
    participant.destroyReader(reader);
    try participant.step(0);
    const replacement = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    for (0..4) |_| bus.tick();
    try std.testing.expect(participant.tryLoan(writer, &.{}, 4) == null);
    try std.testing.expectEqual(original, entry.topic);
    try std.testing.expectEqual(mapped, bus.memoryStats().mapped_bytes);
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
    try std.testing.expectEqualStrings("held", old.payload);
    try writer.write("copy");
    const sample = replacement.take(allocator) orelse return error.NoFallback;
    defer allocator.free(sample.payload);
    try std.testing.expectEqualStrings("copy", sample.payload);
    try std.Io.Dir.cwd().deleteDir(std.testing.io, pointer);
    bus.tick();
    var next = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingRestoredLoan;
    defer next.discard();
    try std.testing.expect(next.bus.?.sample.topic != original);
    old.discard();
    bus.tick();
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
}

test "local IPC restart preserves fallback across every preparation allocation failure" {
    const allocator = std.testing.allocator;
    for (0..5) |fail_index| {
        const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-oom-{d}-{d}", .{ std.os.linux.getpid(), fail_index });
        defer allocator.free(dir);
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
        var participant = try init(allocator, dir, 164);
        defer participant.deinit();
        const bus = participant.local_bus.?;
        defer cleanup(bus.registry, allocator);
        const name = "restart/oom";
        const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
        const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
        var old = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
        defer old.discard();
        @memcpy(old.payload[0..4], "held");
        const entry = bus.entries.get(name).?;
        const original = entry.topic;
        const mapped = bus.memoryStats().mapped_bytes;
        participant.destroyReader(reader);
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        bus.allocator = failing.allocator();
        defer bus.allocator = allocator;
        const replacement = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(original, entry.topic);
        try std.testing.expectEqual(mapped, bus.memoryStats().mapped_bytes);
        try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
        try std.testing.expectEqualStrings("held", old.payload);
        try std.testing.expect(participant.tryLoan(writer, &.{}, 4) == null);
        try writer.write("copy");
        const sample = replacement.take(allocator) orelse return error.NoFallback;
        defer allocator.free(sample.payload);
        try std.testing.expectEqualStrings("copy", sample.payload);
        bus.allocator = allocator;
        bus.tick();
        var next = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingRestoredLoan;
        defer next.discard();
        try std.testing.expect(next.bus.?.sample.topic != original);
        old.discard();
        bus.tick();
        try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
    }
}

test "local IPC restart drains old queued data before following a generation" {
    const allocator = std.testing.allocator;
    for ([_]bool{ true, false }) |lean| {
        const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-restart-drain-{d}-{d}", .{ std.os.linux.getpid(), @intFromBool(lean) });
        defer allocator.free(dir);
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
        const config: ddsz.ParticipantConfig = .{
            .domain_id = 163,
            .interface_ip = .{ 127, 0, 0, 1 },
            .local_ipc = true,
            .local_ipc_lean = lean,
            .local_ipc_grow = true,
            .local_ipc_registry_dir = dir,
            .local_ipc_max_payload = 128,
            .local_ipc_zero_copy_threshold = 0,
        };
        var sender = try ddsz.Participant.init(allocator, config);
        defer sender.deinit();
        defer cleanup(sender.local_bus.?.registry, allocator);
        var receiver = try ddsz.Participant.init(allocator, config);
        defer receiver.deinit();
        const name = "restart/drain";
        const writer = try sender.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
        const reader = try receiver.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
        try match(&sender, &receiver, writer, reader);
        var old = sender.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
        defer old.discard();
        @memcpy(old.payload[0..4], "old!");
        try old.publish(4);
        const entry = receiver.local_bus.?.entries.get(name).?;
        const original = entry.topic;
        try std.testing.expect(if (lean) original.stats().queued != 0 else entry.reader_slots.items[0].subscriber.ring.len() != 0);
        const large = try allocator.alloc(u8, 16 * 1024);
        defer allocator.free(large);
        @memset(large, 0x6d);
        try writer.writeBatch(&.{large});
        receiver.local_bus.?.tick();
        try std.testing.expectEqual(original, entry.topic);
        var first = try reader.takeLoan(allocator, 1);
        defer first.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), first.samples.len);
        try std.testing.expect(first.ipc_held.len != 0 and first.ipc_held[0] != null);
        try std.testing.expectEqualStrings("old!", first.samples[0].payload);
        const deadline = ddsz.rtps.types.monotonicNanos() + 3 * std.time.ns_per_s;
        var delivered = false;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try sender.step(1);
            try receiver.step(1);
            if (reader.take(allocator)) |sample| {
                defer allocator.free(sample.payload);
                try std.testing.expect(!delivered);
                try std.testing.expectEqualSlices(u8, large, sample.payload);
                delivered = true;
            }
            // RTPS fallback can arrive before the throttled generation
            // follow. Require both delivery and native migration to finish.
            if (delivered and entry.topic != original) break;
        }
        try std.testing.expect(delivered);
        try std.testing.expect(entry.topic != original);
        try std.testing.expectEqualStrings("old!", first.samples[0].payload);
        first.deinit(allocator);
        receiver.local_bus.?.tick();
        try std.testing.expectEqual(@as(usize, 0), receiver.local_bus.?.memoryStats().retired_generations);
        try std.testing.expect(reader.take(allocator) == null);
    }
}
