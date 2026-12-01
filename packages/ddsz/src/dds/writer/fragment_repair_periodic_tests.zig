//! Repeat repairs must recover under a periodic loss phase.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const recovery = @import("recovery.zig");

fn drain(socket: transport.Socket, payload: []const u8, received: *u32) !void {
    var buffer: [4096]u8 = undefined;
    while (try socket.recvFrom(&buffer, null)) |n| {
        var message = try wire.Message.parse(buffer[0..n]);
        while (try message.next()) |sub| {
            if (sub.kind != .data_frag) continue;
            const data = try wire.DataFragView.parse(sub);
            try std.testing.expect(data.fragment_start == 1 or data.fragment_start == 3);
            try std.testing.expectEqual(@as(i64, 1), data.sn.toI64());
            const offset = @as(usize, data.fragment_start - 1) * 1024;
            try std.testing.expectEqualSlices(u8, payload[offset .. offset + 1024], data.payload);
            received.* |= @as(u32, 1) << @intCast(data.fragment_start - 1);
        }
    }
}

pub fn verify(comptime Participant: type, comptime handle: anytype, comptime retry: anytype) !void {
    var socket = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer socket.close();
    var bound: std.os.linux.sockaddr.in = undefined;
    var len: std.os.linux.socklen_t = @sizeOf(@TypeOf(bound));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(socket.fd, @ptrCast(&bound), &len)));
    const dest = transport.Address.v4(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, bound.port));
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 226,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
        .fragment_size = 1024,
        .max_datagram_bytes = 32000,
        .drop_every_n = 2,
    });
    defer participant.deinit();
    const writer = try participant.createWriter("ddsz/periodic-repair", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .durability = .{ .kind = .transient_local } },
    });
    const payload = [_]u8{0x37} ** 3072;
    try writer.write(&payload);
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x43} ** 12 };
    const reader_guid = types.Guid.init(prefix, types.EntityId.fromU32(0x104));
    const locator = types.Locator.udpV4(dest.ip, dest.port);
    try participant.remote_endpoints.put(std.testing.allocator, reader_guid, .{
        .guid = reader_guid,
        .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
        .kind = .reader,
        .topic_name = try std.testing.allocator.dupe(u8, "ddsz/periodic-repair"),
        .type_name = try std.testing.allocator.dupe(u8, "Raw"),
        .reliability = .reliable,
        .durability = .volatile_,
        .history_depth = 1,
        .unicast = locator,
    });
    try writer.matched.append(std.testing.allocator, .{ .guid = reader_guid, .locator = locator, .reliable = true });
    var missing: types.FragmentNumberSet = .{ .base = 1 };
    missing.add(1);
    missing.add(3);
    handle(&participant, .{ .reader_id = reader_guid.entity, .writer_id = writer.guid.entity, .sn = types.SequenceNumber.fromI64(1), .fragment_set = missing, .count = 1 }, dest, prefix);
    var received: u32 = 0;
    try drain(socket, &payload, &received);
    try std.testing.expect(received == 0b001 or received == 0b100);
    for (0..recovery.max_retries) |_| {
        const due = participant.repair_queue.next_ns;
        if (due == 0 or received == 0b101) break;
        recovery.pump(&participant, due, retry);
        try drain(socket, &payload, &received);
    }
    if (received != 0b101) std.debug.print("periodic repair: the same requested fragment remained in the dropped packet phase\n", .{});
    try std.testing.expectEqual(@as(u32, 0b101), received);
}
