//! Outstanding writer loans must keep their original IPC generation/layout.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;
const gpa = std.testing.allocator;

test "generation switch preserves an outstanding writer loan and falls back correctly" {
    const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-loan-generation-{d}", .{std.os.linux.getpid()});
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
        .local_ipc_grow = true,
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
    // Batch fitting requests growth before trying to allocate from the old
    // direct block, which is still exclusively loaned to `old`.
    try writer.writeBatch(&.{large});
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
    try old.publish(4);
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
