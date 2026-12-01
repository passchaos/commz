//! A datagram must be fully processed before requesting its later DATA.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const sedp = @import("../../discovery/sedp.zig");
const transport = @import("../../transport/socket.zig");
const feedback = @import("feedback_wire_tests.zig");
const security = @import("../security_endpoint.zig");

pub const Protection = enum { none, control, rtps };

pub fn verify(comptime Participant: type, comptime update: anytype, comptime heartbeat: anytype, comptime datagram: anytype, comptime samples: u32, comptime protection: Protection) !void {
    var socket = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer socket.close();
    const dest = try feedback.address(socket);
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const reader = try participant.createReader("ddsz/datagram-feedback", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_all } },
    });
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x71} ** 12 };
    const writer = types.Guid.init(prefix, types.EntityId.fromU32(0x103));
    var announcement: std.ArrayList(u8) = .empty;
    defer announcement.deinit(std.testing.allocator);
    try sedp.writeEndpointData(std.testing.allocator, &announcement, .{
        .guid = writer,
        .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/datagram-feedback",
        .type_name = "Raw",
        .qos = .{ .reliability = .{ .kind = .reliable } },
        .unicast_locator = types.Locator.udpV4(dest.ip, dest.port),
    });
    update(&participant, wire.DataView{
        .flags = wire.Flag.endian | wire.Flag.data,
        .endian = .little,
        .reader_id = types.EntityId.sedp_publications_reader,
        .writer_id = types.EntityId.sedp_publications_writer,
        .sn = types.SequenceNumber.fromI64(1),
        .inline_qos = null,
        .payload = announcement.items,
    }, dest, prefix);
    // The SEDP ACK goes to this source socket; drain it before user feedback.
    var buffer: [4096]u8 = undefined;
    while (try socket.recvFrom(&buffer, null) != null) {}
    var key: ?security.KeyMaterial = null;
    if (protection != .none) {
        var prng = std.Random.DefaultPrng.init(0x71);
        reader.security = security.ReaderState.init(prng.random(), 44, true);
        key = reader.security.?.material;
        const endpoint = participant.remote_endpoints.getPtr(writer).?;
        endpoint.has_security_info = true;
        endpoint.security_info = .{
            .security_attributes = sedp.EndpointSecurityInfo.is_valid | sedp.EndpointSecurityInfo.submessage_protected,
            .plugin_security_attributes = sedp.EndpointSecurityInfo.plugin_is_valid | sedp.EndpointSecurityInfo.plugin_submessage_encrypted,
        };
        if (protection == .rtps) try participant.remote_participant_keys.put(std.testing.allocator, prefix, key.?);
    }
    heartbeat(&participant, wire.HeartbeatView{
        .reader_id = reader.guid.entity,
        .writer_id = writer.entity,
        .first_sn = types.SequenceNumber.fromI64(1),
        .last_sn = types.SequenceNumber.fromI64(32),
        .count = 1,
    }, dest, prefix);
    _ = try feedback.receive(socket, key);
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(std.testing.allocator);
    var builder = try wire.Builder.init(std.testing.allocator, &packet, prefix, .little);
    try builder.addInfoDst(participant.guid_prefix);
    const payload = [_]u8{0x34} ** 16;
    var expected_reader = reader.guid.entity;
    if (samples == 0) {
        const second = try participant.createReader("ddsz/datagram-feedback", "Raw", .{
            .qos = .{ .reliability = .{ .kind = .reliable } },
        });
        expected_reader = second.guid.entity;
        try builder.addHeartbeatFrag(second.guid.entity, writer.entity, types.SequenceNumber.fromI64(2), 1, 2);
        try builder.addHeartbeatFrag(second.guid.entity, writer.entity, types.SequenceNumber.fromI64(2), 1, 3);
    }
    for (1..samples + 1) |sn| {
        try builder.addData(reader.guid.entity, writer.entity, types.SequenceNumber.fromI64(@intCast(sn)), null, &payload, false);
    }
    if (protection == .rtps) {
        var prng = std.Random.DefaultPrng.init(0x72);
        const encoded = try security.encodeRtpsMessage(std.testing.allocator, &key.?, .aes256_gcm, packet.items, prng.random());
        defer std.testing.allocator.free(encoded);
        datagram(&participant, encoded, dest);
    } else {
        datagram(&participant, packet.items, dest);
    }
    var count: usize = 0;
    var last: wire.AckNackView = undefined;
    while (try socket.recvFrom(&buffer, null)) |n| {
        var message = try wire.Message.parse(buffer[0..n]);
        while (try message.next()) |sub| {
            if (sub.kind == .sec_prefix and key != null) {
                const decoded = try security.decodeProtectedSubmessage(std.testing.allocator, &key.?, buffer[sub.offset..n], null);
                defer std.testing.allocator.free(decoded.plaintext);
                var inner: wire.Message = .{ .header = message.header, .datagram = decoded.plaintext, .pos = 0 };
                while (try inner.next()) |plain| {
                    if (plain.kind == .acknack) {
                        last = try wire.AckNackView.parse(plain);
                        count += 1;
                    }
                }
            }
            if (sub.kind == .acknack) {
                if (key != null) return error.UnprotectedFeedback;
                last = try wire.AckNackView.parse(sub);
                count += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(expected_reader, last.reader_id);
    try std.testing.expectEqual(@as(i64, samples + 1), last.sn_set.base.toI64());
    try std.testing.expectEqual(@as(u32, 32 - samples), last.sn_set.num_bits);
    if (samples < 32) try std.testing.expect(last.sn_set.contains(types.SequenceNumber.fromI64(samples + 1)));
    var taken: u32 = 0;
    while (reader.takeInto(&buffer)) |sample| {
        try std.testing.expectEqualSlices(u8, &payload, sample.payload);
        taken += 1;
    }
    try std.testing.expectEqual(samples, taken);
}
