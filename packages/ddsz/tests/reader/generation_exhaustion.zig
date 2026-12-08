//! Native replacement must preserve fallback and all captured generations.
const std = @import("std");
const ddsz = @import("ddsz");
const reliability = ddsz.dds.qos.Reliability{ .kind = .best_effort };

fn init(allocator: std.mem.Allocator, dir: []const u8, lean: bool, grow: bool) !ddsz.Participant {
    return ddsz.Participant.init(allocator, .{
        .domain_id = 162,
        .interface_ip = .{ 127, 0, 0, 1 },
        .local_ipc = true,
        .local_ipc_lean = lean,
        .local_ipc_grow = grow,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = 128,
        .local_ipc_zero_copy_threshold = 0,
    });
}

fn cleanup(registry: anytype, allocator: std.mem.Allocator) void {
    const entries = registry.list(allocator) catch &.{};
    defer allocator.free(entries);
    for (entries) |entry| _ = registry.remove(entry.nameSlice());
}

test "generation replacement retries the first reader slot after storage allocation fails" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-generation-reader-oom-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, true, false);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "generation/reader-oom";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const entry = bus.entries.get(name).?;
    const original = entry.topic;
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    bus.allocator = failing.allocator();
    defer bus.allocator = allocator;
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(entry.degraded);
    try std.testing.expect(reader.bus_slot_entry == null);
    try writer.write("copy");
    const fallback = reader.take(allocator) orelse return error.NoFallback;
    defer allocator.free(fallback.payload);
    try std.testing.expectEqualStrings("copy", fallback.payload);
    bus.allocator = allocator;
    bus.tick();
    try std.testing.expect(entry.topic != original);
    var next = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingRestoredLoan;
    defer next.discard();
    @memcpy(next.payload[0..4], "next");
    try next.publish(4);
    var current = try reader.takeLoan(allocator, 1);
    defer current.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), current.samples.len);
    try std.testing.expect(current.ipc_held.len != 0 and current.ipc_held[0] != null);
    try std.testing.expectEqualStrings("next", current.samples[0].payload);
}

test "generation replacement removes every newly created growth mapping after publication fails" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-generation-growth-rollback-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, true, true);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "generation/growth-rollback";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var old = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer old.discard();
    @memcpy(old.payload[0..4], "held");
    const entry = bus.entries.get(name).?;
    const original = entry.topic;
    // Charge already-registered wake targets before testing replacement
    // rollback; that separate live mapping is not part of the new generation.
    bus.tick();
    const mapped = bus.memoryStats().mapped_bytes;
    const entries = try bus.registry.list(allocator);
    defer allocator.free(entries);
    const pointer = try std.fmt.allocPrint(allocator, "{s}/{s}.cur", .{ dir, entry.base_ipc_name });
    defer allocator.free(pointer);
    std.Io.Dir.cwd().deleteFile(std.testing.io, pointer) catch {};
    try std.Io.Dir.cwd().createDir(std.testing.io, pointer, .default_dir);
    const large = try allocator.alloc(u8, 16 * 1024);
    defer allocator.free(large);
    @memset(large, 0x6c);
    for (0..4) |_| {
        try writer.writeBatch(&.{large});
        const sample = reader.take(allocator) orelse return error.NoFallback;
        defer allocator.free(sample.payload);
        try std.testing.expectEqualSlices(u8, large, sample.payload);
        try std.testing.expectEqual(original, entry.topic);
        try std.testing.expectEqual(mapped, bus.memoryStats().mapped_bytes);
        const current_entries = try bus.registry.list(allocator);
        defer allocator.free(current_entries);
        try std.testing.expectEqual(entries.len, current_entries.len);
        try std.testing.expectEqualStrings("held", old.payload);
    }
    try std.Io.Dir.cwd().deleteDir(std.testing.io, pointer);
    try writer.writeBatch(&.{large});
    try std.testing.expect(entry.topic != original);
    var received = try reader.takeLoan(allocator, 1);
    defer received.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), received.samples.len);
    try std.testing.expectEqualSlices(u8, large, received.samples[0].payload);
    old.discard();
    bus.tick();
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
}

test "generation replacement restores a direct topic after its last block generation" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-generation-direct-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, true, false);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "generation/direct-exhaustion";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const original = bus.entries.get(name).?.topic;
    original.arena.directBlock().generation.store(std.math.maxInt(u32) - 1, .release);
    var last = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer last.discard();
    try std.testing.expectEqual(std.math.maxInt(u32), last.bus.?.sample.handle.generation);
    last.discard();
    try std.testing.expect(participant.tryLoan(writer, &.{}, 4) == null);
    try std.testing.expect(original.segment.isStale());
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
}

test "generation replacement keeps an old fanout view while retiring a different terminal block" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-generation-fanout-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try init(allocator, dir, false, false);
    defer participant.deinit();
    const bus = participant.local_bus.?;
    defer cleanup(bus.registry, allocator);
    const name = "generation/fanout-exhaustion";
    const writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = reliability } });
    var initial = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
    defer initial.discard();
    const original = initial.bus.?.sample.topic;
    @memcpy(initial.payload[0..4], "held");
    try initial.publish(4);
    var held = try reader.takeLoan(allocator, 1);
    defer held.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), held.samples.len);
    try std.testing.expect(held.ipc_held.len != 0 and held.ipc_held[0] != null);
    const terminal_block = try original.arena.blockAtIndex(1);
    terminal_block.generation.store(std.math.maxInt(u32), .release);
    var terminal = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingTerminalLoan;
    defer terminal.discard();
    try std.testing.expectEqual(terminal_block, terminal.bus.?.sample.block.?);
    try std.testing.expectEqual(std.math.maxInt(u32), terminal.bus.?.sample.handle.generation);
    terminal.discard();
    try std.testing.expect(original.segment.isStale());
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
    try std.testing.expectEqualStrings("held", held.samples[0].payload);
    try std.testing.expect(bus.memoryStats().retired_generations != 0);
    held.deinit(allocator);
    bus.tick();
    try std.testing.expectEqual(@as(usize, 0), bus.memoryStats().retired_generations);
}
