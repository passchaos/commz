//! Fragment repair must target the discovered reader, not its sending socket.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");

fn address(socket: transport.Socket) !transport.Address {
    var bound: std.os.linux.sockaddr.in = undefined;
    var len: std.os.linux.socklen_t = @sizeOf(@TypeOf(bound));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(socket.fd, @ptrCast(&bound), &len)));
    return transport.Address.v4(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, bound.port));
}

const Received = struct { data: bool = false, heartbeat: bool = false, range_heartbeat: bool = false, combined: bool = false };
const source_timestamp: types.Timestamp = .{ .seconds = 123, .fraction = 456 };

fn drain(socket: transport.Socket, received: *Received, payload: []const u8, budget: usize) !void {
    var buffer: [4096]u8 = undefined;
    while (try socket.recvFrom(&buffer, null)) |n| {
        try std.testing.expect(n <= budget);
        var message = try wire.Message.parse(buffer[0..n]);
        var timestamp: ?types.Timestamp = null;
        var data_here = false;
        var heartbeat_here = false;
        var range_here = false;
        while (try message.next()) |sub| {
            switch (sub.kind) {
                .info_ts => timestamp = (try wire.InfoTimestampView.parse(sub)).timestamp,
                .data_frag => {
                    const data = try wire.DataFragView.parse(sub);
                    try std.testing.expectEqual(@as(u32, 2), data.fragment_start);
                    try std.testing.expectEqual(@as(u16, 1), data.fragments_in_submessage);
                    try std.testing.expectEqual(@as(u16, 1024), data.fragment_size);
                    try std.testing.expectEqual(@as(u32, 2048), data.sample_size);
                    try std.testing.expectEqualSlices(u8, payload[1024..], data.payload);
                    try std.testing.expectEqual(source_timestamp, timestamp.?);
                    received.data = true;
                    data_here = true;
                },
                .heartbeat_frag => {
                    const beat = try wire.HeartbeatFragView.parse(sub);
                    try std.testing.expectEqual(@as(i64, 1), beat.sn.toI64());
                    try std.testing.expectEqual(@as(u32, 2), beat.last_fragment_num);
                    received.heartbeat = true;
                    heartbeat_here = true;
                },
                .heartbeat => {
                    const beat = try wire.HeartbeatView.parse(sub);
                    try std.testing.expectEqual(@as(i64, 1), beat.first_sn.toI64());
                    try std.testing.expectEqual(@as(i64, 1), beat.last_sn.toI64());
                    try std.testing.expect((sub.flags & wire.Flag.final) == 0);
                    received.range_heartbeat = true;
                    range_here = true;
                },
                else => {},
            }
        }
        received.combined = received.combined or (data_here and heartbeat_here and range_here);
    }
}

pub fn verify(comptime Participant: type, comptime handle: anytype, budget: usize, combined: bool) !void {
    return verifyCommon(Participant, handle, null, budget, combined, false);
}

pub fn verifyRetry(comptime Participant: type, comptime handle: anytype, comptime ack: anytype) !void {
    return verifyCommon(Participant, handle, ack, 32000, true, true);
}

fn verifyCommon(comptime Participant: type, comptime handle: anytype, comptime ack: anytype, budget: usize, combined: bool, comptime retry: bool) !void {
    var advertised = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer advertised.close();
    var control_source = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer control_source.close();
    const reader_addr = try address(advertised);
    const source_addr = try address(control_source);
    try std.testing.expect(reader_addr.port != source_addr.port);

    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 220,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
        .fragment_size = 1024,
        .max_datagram_bytes = budget,
    });
    defer participant.deinit();
    if (retry) try participant.step(0);
    const writer = try participant.createWriter("ddsz/fragment-repair", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .durability = .{ .kind = .transient_local } },
    });
    const payload = [_]u8{0x35} ** 2048;
    try writer.writeWithParams(&payload, .{ .source_timestamp = source_timestamp });
    try std.testing.expectEqual(@as(usize, 1), writer.historySlice().len);
    const peer_prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x41} ** 12 };
    const reader_guid = types.Guid.init(peer_prefix, types.EntityId.fromU32(0x00000104));
    const locator = types.Locator.udpV4(reader_addr.ip, reader_addr.port);
    try participant.remote_endpoints.put(std.testing.allocator, reader_guid, .{
        .guid = reader_guid,
        .participant_guid = types.Guid.init(peer_prefix, types.EntityId.participant),
        .kind = .reader,
        .topic_name = try std.testing.allocator.dupe(u8, "ddsz/fragment-repair"),
        .type_name = try std.testing.allocator.dupe(u8, "Raw"),
        .reliability = .reliable,
        .durability = .volatile_,
        .history_depth = 1,
        .unicast = locator,
    });
    try writer.matched.append(std.testing.allocator, .{ .guid = reader_guid, .locator = locator, .reliable = true });
    var missing: types.FragmentNumberSet = .{ .base = 1 };
    missing.add(2);
    handle(&participant, .{ .reader_id = reader_guid.entity, .writer_id = writer.guid.entity, .sn = writer.historySlice()[0].sn, .fragment_set = missing, .count = 1 }, source_addr, peer_prefix);

    var correct: Received = .{};
    var wrong: Received = .{};
    const deadline = types.monotonicNanos() + 100 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try drain(advertised, &correct, &payload, budget);
        try drain(control_source, &wrong, &payload, budget);
        if (correct.data and correct.heartbeat and correct.range_heartbeat) break;
        std.atomic.spinLoopHint();
    }
    if (!correct.data) std.debug.print("NACK_FRAG repair: advertised data={}, control-source data={}\n", .{ correct.data, wrong.data });
    try std.testing.expect(correct.data and correct.heartbeat and correct.range_heartbeat);
    try std.testing.expect(!wrong.data and !wrong.heartbeat and !wrong.range_heartbeat);
    try std.testing.expectEqual(combined, correct.combined);

    if (retry) {
        // The observer sends no second NACK_FRAG: the writer must recover
        // a lost repair using its own deadline, then stop once ACKed.
        var repeated: Received = .{};
        const retry_deadline = types.monotonicNanos() + 40 * std.time.ns_per_ms;
        while (!repeated.data and types.monotonicNanos() < retry_deadline) {
            try participant.step(20);
            try drain(advertised, &repeated, &payload, budget);
        }
        if (!repeated.data) std.debug.print("NACK_FRAG repair: no retry arrived without another reader request\n", .{});
        try std.testing.expect(repeated.data and repeated.heartbeat and repeated.range_heartbeat);

        const received = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(2));
        ack(&participant, .{ .reader_id = reader_guid.entity, .writer_id = writer.guid.entity, .sn_set = received, .count = 2 }, source_addr, peer_prefix);
        var after_ack: Received = .{};
        const ack_deadline = types.monotonicNanos() + 25 * std.time.ns_per_ms;
        while (types.monotonicNanos() < ack_deadline) {
            try participant.step(10);
            try drain(advertised, &after_ack, &payload, budget);
        }
        try std.testing.expect(!after_ack.data);
    }
}
