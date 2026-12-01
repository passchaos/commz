//! Whole-sample repair packet grouping and writer-driven retry lifecycle.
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

const source_time: types.Timestamp = .{ .seconds = 123, .fraction = 456 };
const Received = struct { data: usize = 0, heartbeat: usize = 0, combined: bool = false };

fn drain(socket: transport.Socket, received: *Received, payload: []const u8, budget: usize) !void {
    var buffer: [4096]u8 = undefined;
    while (try socket.recvFrom(&buffer, null)) |n| {
        try std.testing.expect(n <= budget);
        var message = try wire.Message.parse(buffer[0..n]);
        var timestamp: ?types.Timestamp = null;
        var data_here = false;
        var heartbeat_here = false;
        while (try message.next()) |sub| {
            switch (sub.kind) {
                .info_ts => timestamp = (try wire.InfoTimestampView.parse(sub)).timestamp,
                .data => {
                    const data = try wire.DataView.parse(sub);
                    try std.testing.expectEqual(@as(i64, 1), data.sn.toI64());
                    try std.testing.expectEqualSlices(u8, payload, data.payload);
                    try std.testing.expectEqual(source_time, timestamp.?);
                    received.data += 1;
                    data_here = true;
                },
                .heartbeat => {
                    const beat = try wire.HeartbeatView.parse(sub);
                    try std.testing.expectEqual(@as(i64, 1), beat.first_sn.toI64());
                    try std.testing.expectEqual(@as(i64, 1), beat.last_sn.toI64());
                    try std.testing.expect((sub.flags & wire.Flag.final) == 0);
                    received.heartbeat += 1;
                    heartbeat_here = true;
                },
                else => {},
            }
        }
        received.combined = received.combined or (data_here and heartbeat_here);
    }
}

pub fn verifyPacking(comptime Participant: type, comptime handle: anytype, budget: usize, combined: bool) !void {
    return verifyCommon(Participant, handle, budget, combined, false, 1024, false);
}

pub fn verifyRetry(comptime Participant: type, comptime handle: anytype) !void {
    return verifyCommon(Participant, handle, 32000, true, true, 1024, false);
}

pub fn verifyWithoutFragments(comptime Participant: type, comptime handle: anytype) !void {
    return verifyCommon(Participant, handle, 32000, true, true, 0, false);
}

pub fn verifyUnmatched(comptime Participant: type, comptime handle: anytype) !void {
    return verifyCommon(Participant, handle, 32000, true, false, 1024, true);
}

fn verifyCommon(comptime Participant: type, comptime handle: anytype, budget: usize, combined: bool, comptime retry: bool, fragment_size: u16, comptime unmatched: bool) !void {
    var advertised = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer advertised.close();
    var control = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer control.close();
    const dest = try address(advertised);
    const source = try address(control);
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 227,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
        .max_datagram_bytes = budget,
        .fragment_size = fragment_size,
    });
    defer participant.deinit();
    if (retry) try participant.step(0);
    const writer = try participant.createWriter("ddsz/sample-repair", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .durability = .{ .kind = .transient_local } },
    });
    const payload = [_]u8{0x39} ** 128;
    try writer.writeWithParams(&payload, .{ .source_timestamp = source_time });
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x44} ** 12 };
    const reader = types.Guid.init(prefix, types.EntityId.fromU32(0x104));
    const locator = types.Locator.udpV4(dest.ip, dest.port);
    try participant.remote_endpoints.put(std.testing.allocator, reader, .{
        .guid = reader,
        .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
        .kind = .reader,
        .topic_name = try std.testing.allocator.dupe(u8, "ddsz/sample-repair"),
        .type_name = try std.testing.allocator.dupe(u8, "Raw"),
        .reliability = .reliable,
        .durability = .volatile_,
        .history_depth = 1,
        .unicast = locator,
    });
    try writer.matched.append(std.testing.allocator, .{ .guid = reader, .locator = locator, .reliable = true });
    var missing = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(1));
    missing.add(types.SequenceNumber.fromI64(1));
    handle(&participant, .{ .reader_id = if (unmatched) types.EntityId.fromU32(0x204) else reader.entity, .writer_id = writer.guid.entity, .sn_set = missing, .count = 1 }, source, prefix);
    var initial: Received = .{};
    var wrong: Received = .{};
    try drain(advertised, &initial, &payload, budget);
    try drain(control, &wrong, &payload, budget);
    if (unmatched) {
        try std.testing.expectEqual(@as(usize, 0), initial.data + initial.heartbeat + wrong.data + wrong.heartbeat);
        return;
    }
    try std.testing.expect(initial.data > 0 and initial.heartbeat > 0);
    try std.testing.expectEqual(@as(usize, 0), wrong.data + wrong.heartbeat);
    if (!retry) {
        if (initial.combined != combined) std.debug.print("ACKNACK repair: data and heartbeat combined={}\n", .{initial.combined});
        try std.testing.expectEqual(combined, initial.combined);
    } else {
        var repeated: Received = .{};
        const deadline = types.monotonicNanos() + 45 * std.time.ns_per_ms;
        while (repeated.data == 0 and types.monotonicNanos() < deadline) {
            try participant.step(20);
            try drain(advertised, &repeated, &payload, budget);
        }
        if (repeated.data == 0) std.debug.print("ACKNACK repair: no retry arrived without another reader request\n", .{});
        try std.testing.expect(repeated.data > 0 and repeated.combined);
        const acked = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(2));
        handle(&participant, .{ .reader_id = reader.entity, .writer_id = writer.guid.entity, .sn_set = acked, .count = 2 }, source, prefix);
        var after_ack: Received = .{};
        const ack_deadline = types.monotonicNanos() + 25 * std.time.ns_per_ms;
        while (types.monotonicNanos() < ack_deadline) {
            try participant.step(10);
            try drain(advertised, &after_ack, &payload, budget);
        }
        try std.testing.expectEqual(@as(usize, 0), after_ack.data);
    }
}
