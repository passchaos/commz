//! A new volatile reliable reader needs its join baseline before live range.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");

fn receive(socket: transport.Socket, beats: []wire.HeartbeatView) !usize {
    var buffer: [1024]u8 = undefined;
    const deadline = types.monotonicNanos() + std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        if (try socket.recvFrom(&buffer, null)) |n| {
            var message = try wire.Message.parse(buffer[0..n]);
            var count: usize = 0;
            while (try message.next()) |sub| {
                if (sub.kind != .heartbeat) continue;
                if (count == beats.len) return error.TooManyHeartbeats;
                beats[count] = try wire.HeartbeatView.parse(sub);
                count += 1;
            }
            return count;
        }
        std.atomic.spinLoopHint();
    }
    return error.MissingHeartbeat;
}

pub fn verify(comptime Participant: type, comptime add: anytype, comptime emit: anytype, comptime ack: anytype, join_sn: i64, durable: bool) !void {
    var socket = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer socket.close();
    var bound: std.os.linux.sockaddr.in = undefined;
    var bound_len: std.os.linux.socklen_t = @sizeOf(@TypeOf(bound));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(socket.fd, @ptrCast(&bound), &bound_len)));
    const dest = transport.Address.v4(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, bound.port));
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 222,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const writer = try participant.createWriter("ddsz/initial-heartbeat", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .durability = .{ .kind = if (durable) .transient_local else .volatile_ } },
    });
    writer.next_sn = join_sn;
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x48} ** 12 };
    const reader_guid = types.Guid.init(prefix, types.EntityId.fromU32(0x00000104));
    try participant.remote_endpoints.put(std.testing.allocator, reader_guid, .{
        .guid = reader_guid,
        .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
        .kind = .reader,
        .topic_name = try std.testing.allocator.dupe(u8, "ddsz/initial-heartbeat"),
        .type_name = try std.testing.allocator.dupe(u8, "Raw"),
        .reliability = .reliable,
        .durability = if (durable) .transient_local else .volatile_,
        .history_depth = 1,
        .unicast = types.Locator.udpV4(dest.ip, dest.port),
    });
    participant.mutex.lock();
    add(&participant, writer, participant.remote_endpoints.getPtr(reader_guid).?);
    participant.mutex.unlock();
    // Matching happened before these live sequences were allocated.
    writer.next_sn = join_sn + 16;
    try emit(&participant, dest, prefix, writer, reader_guid.entity, false);
    var beats: [2]wire.HeartbeatView = undefined;
    const n = try receive(socket, &beats);
    if (durable) {
        try std.testing.expectEqual(@as(usize, 1), n);
        try std.testing.expectEqual(join_sn + 15, beats[0].last_sn.toI64());
    } else {
        if (n != 2) std.debug.print("initial heartbeat: live range arrived without a join-baseline heartbeat\n", .{});
        try std.testing.expectEqual(@as(usize, 2), n);
        try std.testing.expectEqual(join_sn, beats[0].first_sn.toI64());
        try std.testing.expectEqual(join_sn - 1, beats[0].last_sn.toI64());
        try std.testing.expectEqual(join_sn + 15, beats[1].last_sn.toI64());
        try std.testing.expect(beats[1].count > beats[0].count);
    }
    const received = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(join_sn + 1));
    ack(&participant, .{ .reader_id = reader_guid.entity, .writer_id = writer.guid.entity, .sn_set = received, .count = 1 }, dest, prefix);
    try emit(&participant, dest, prefix, writer, reader_guid.entity, false);
    try std.testing.expectEqual(@as(usize, 1), try receive(socket, &beats));
    try std.testing.expectEqual(join_sn + 15, beats[0].last_sn.toI64());
}
