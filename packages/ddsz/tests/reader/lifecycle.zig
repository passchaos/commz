const std = @import("std");
const ddsz = @import("ddsz");

test "local IPC writer unregister preserves native delivery across repeated recreation" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-writer-lifecycle-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try ddsz.Participant.init(allocator, .{
        .domain_id = 184,
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = 128,
        .local_ipc_zero_copy_threshold = 0,
    });
    defer participant.deinit();
    const bus = participant.local_bus.?;
    const registry = bus.registry;
    defer {
        const entries = registry.list(allocator) catch &.{};
        defer allocator.free(entries);
        for (entries) |entry| _ = registry.remove(entry.nameSlice());
    }
    const name = "lifecycle/writer";
    var writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    var previous_guid: ?ddsz.rtps.types.Guid = null;
    for (0..32) |index| {
        if (index != 0) writer = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
        bus.registerWriter(writer); // Duplicate registration must be idempotent.
        const entry = bus.entries.get(name).?;
        try std.testing.expectEqual(@as(u32, 1), entry.writer_count);
        try std.testing.expect(!entry.degraded);
        try std.testing.expect(bus.endpointCapability(name, writer.guid, false) != null);
        if (previous_guid) |old| try std.testing.expect(bus.endpointCapability(name, old, false) == null);
        var loan = participant.tryLoan(writer, &.{}, 4) orelse return error.MissingNativeLoan;
        defer loan.discard();
        std.mem.writeInt(u32, loan.payload[0..4], @intCast(index), .little);
        try loan.publish(4);
        var view = reader.takeBorrowed() orelse return error.MissingNativeView;
        try std.testing.expectEqual(@as(u32, @intCast(index)), std.mem.readInt(u32, view.payload[0..4], .little));
        view.release();
        previous_guid = writer.guid;
        participant.destroyWriter(writer);
        try std.testing.expectEqual(@as(u32, 0), entry.writer_count);
        try std.testing.expect(!entry.degraded);
        try participant.step(0);
    }
}

test "local IPC writer unregister preserves live native data after registration allocation failure" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-writer-oom-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try ddsz.Participant.init(allocator, .{
        .domain_id = 183,
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = 128,
        .local_ipc_zero_copy_threshold = 0,
    });
    defer participant.deinit();
    const bus = participant.local_bus.?;
    const registry = bus.registry;
    defer {
        const entries = registry.list(allocator) catch &.{};
        defer allocator.free(entries);
        for (entries) |entry| _ = registry.remove(entry.nameSlice());
    }
    const name = "lifecycle/registration-oom";
    const qos = ddsz.dds.qos.Reliability{ .kind = .best_effort };
    const first = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = qos } });
    const reader = try participant.createReader(name, "Raw", .{ .qos = .{ .reliability = qos } });
    const entry = bus.entries.get(name).?;
    try entry.writers.shrinkToLen(allocator);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    const original_allocator = bus.allocator;
    bus.allocator = failing.allocator();
    defer bus.allocator = original_allocator;
    // Participant allocation succeeds; only the native membership vector
    // is forced to fail. The existing SPSC producer must remain usable.
    const second = try participant.createWriter(name, "Raw", .{ .qos = .{ .reliability = qos } });
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(second.bus_entry == null);
    try std.testing.expectEqual(@as(u32, 1), entry.writer_count);
    try std.testing.expect(!entry.degraded);
    try std.testing.expect(bus.endpointCapability(name, second.guid, false) == null);
    try std.testing.expect(participant.tryLoan(second, &.{}, 4) == null);
    var native = participant.tryLoan(first, &.{}, 4) orelse return error.MissingNativeLoan;
    defer native.discard();
    @memcpy(native.payload[0..4], "shm1");
    try native.publish(4);
    try second.write("copy");
    var received: u2 = 0;
    for (0..2) |_| {
        const sample = reader.take(allocator) orelse return error.NoSample;
        defer allocator.free(sample.payload);
        if (std.mem.eql(u8, sample.payload, "shm1")) {
            try std.testing.expect(received & 1 == 0);
            received |= 1;
        } else {
            try std.testing.expectEqualStrings("copy", sample.payload);
            try std.testing.expect(received & 2 == 0);
            received |= 2;
        }
    }
    try std.testing.expectEqual(@as(u2, 3), received);
    try std.testing.expect(reader.take(allocator) == null);
    participant.destroyWriter(second);
    try std.testing.expectEqual(@as(u32, 1), entry.writer_count);
    var next = participant.tryLoan(first, &.{}, 4) orelse return error.MissingNativeLoan;
    defer next.discard();
    @memcpy(next.payload[0..4], "more");
    try next.publish(4);
    var view = reader.takeBorrowed() orelse return error.MissingNativeView;
    defer view.release();
    try std.testing.expectEqualStrings("more", view.payload);
}
