const std = @import("std");
const Participant = @import("../participant.zig").Participant;

test "batch progress: retry starts at the uncommitted history sample" {
    const payload = try std.testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 42);
    const batch: []const []const u8 = &.{ payload, payload, payload };

    for (0..batch.len) |reject_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const allocator = failing.allocator();
        var participant = try Participant.init(allocator, .{
            .domain_id = 185,
            .interface_ip = .{ 127, 0, 0, 1 },
            .multicast = false,
            .track_batch_routes = true,
        });
        defer participant.deinit();
        const writer = try participant.createWriter("batch/progress", "Bytes", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_all },
            },
        });
        defer participant.destroyWriter(writer);
        try writer.history.ensureTotalCapacity(allocator, batch.len);
        try writer.history_arena.chunks.ensureTotalCapacity(allocator, batch.len);
        try writer.history_arena.free_chunks.ensureTotalCapacity(allocator, batch.len);
        const first_sn = writer.next_sn;
        failing.fail_index = failing.alloc_index + reject_index;

        var accepted: usize = undefined;
        try std.testing.expectError(error.OutOfMemory, writer.writeBatchProgress(batch, &accepted));
        try std.testing.expectEqual(reject_index, accepted);
        try std.testing.expectEqual(reject_index, writer.history.items.len);
        try std.testing.expectEqual(first_sn + @as(i64, @intCast(reject_index)), writer.next_sn);
        failing.fail_index = std.math.maxInt(usize);

        var retried: usize = undefined;
        try writer.writeBatchProgress(batch[accepted..], &retried);
        try std.testing.expectEqual(batch.len, accepted + retried);
        const routes = participant.batchRoutingStats();
        try std.testing.expectEqual(@as(u64, batch.len), routes.submitted);
        try std.testing.expectEqual(@as(u64, batch.len), routes.forReason(.disabled));
        try std.testing.expectEqual(batch.len, writer.history.items.len);
        for (writer.history.items, 0..) |sample, i| {
            try std.testing.expectEqual(first_sn + @as(i64, @intCast(i)), sample.sn.toI64());
        }
    }
}
