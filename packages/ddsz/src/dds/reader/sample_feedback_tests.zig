//! Whole-sample feedback retries retain receive windows and crypto material.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const sedp = @import("../../discovery/sedp.zig");
const security = @import("../security_endpoint.zig");
const FragmentAssembly = @import("../fragment.zig").FragmentAssembly;
const feedback = @import("feedback_wire_tests.zig");

pub const Mode = enum { repeats, completed, fragmented, refresh, protected };

fn announce(participant: anytype, comptime update: anytype, writer: types.Guid, dest: transport.Address, source: transport.Address, sn: i64) !void {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(std.testing.allocator);
    try sedp.writeEndpointData(std.testing.allocator, &payload, .{
        .guid = writer,
        .participant_guid = types.Guid.init(writer.prefix, types.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/sample-feedback",
        .type_name = "Raw",
        .qos = .{ .reliability = .{ .kind = .reliable } },
        .unicast_locator = types.Locator.udpV4(dest.ip, dest.port),
    });
    update(participant, wire.DataView{
        .flags = wire.Flag.endian | wire.Flag.data,
        .endian = .little,
        .reader_id = types.EntityId.sedp_publications_reader,
        .writer_id = types.EntityId.sedp_publications_writer,
        .sn = types.SequenceNumber.fromI64(sn),
        .inline_qos = null,
        .payload = payload.items,
    }, source, writer.prefix);
}

pub fn verify(comptime Participant: type, comptime heartbeat: anytype, comptime update: anytype, comptime mode: Mode) !void {
    var socket = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer socket.close();
    var control = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer control.close();
    const dest = try feedback.address(socket);
    const source = try feedback.address(control);
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const reader = try participant.createReader("ddsz/sample-feedback", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x69} ** 12 };
    const writer = types.Guid.init(prefix, types.EntityId.fromU32(0x103));
    try announce(&participant, update, writer, dest, source, 1);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
    var key: ?security.KeyMaterial = null;
    if (mode == .protected) {
        var prng = std.Random.DefaultPrng.init(0x69);
        reader.security = security.ReaderState.init(prng.random(), 43, true);
        key = reader.security.?.material;
        const endpoint = participant.remote_endpoints.getPtr(writer).?;
        endpoint.has_security_info = true;
        endpoint.security_info = .{
            .security_attributes = sedp.EndpointSecurityInfo.is_valid | sedp.EndpointSecurityInfo.submessage_protected,
            .plugin_security_attributes = sedp.EndpointSecurityInfo.plugin_is_valid | sedp.EndpointSecurityInfo.plugin_submessage_encrypted,
        };
    }
    _ = (try participant.remote_endpoints.getPtr(writer).?.ensureRx(std.testing.allocator)).note(2);
    heartbeat(&participant, wire.HeartbeatView{
        .reader_id = reader.guid.entity,
        .writer_id = writer.entity,
        .first_sn = types.SequenceNumber.fromI64(1),
        .last_sn = types.SequenceNumber.fromI64(2),
        .count = 1,
    }, source, prefix);
    const first = try feedback.receive(socket, key);
    try std.testing.expect(first == .ack);
    try std.testing.expectEqual(@as(i32, 1), first.ack.count);
    try std.testing.expectEqual(@as(i64, 1), first.ack.sn_set.base.toI64());
    try std.testing.expect(first.ack.sn_set.contains(types.SequenceNumber.fromI64(1)));
    if (mode == .completed) {
        _ = (try participant.remote_endpoints.getPtr(writer).?.ensureRx(std.testing.allocator)).note(1);
        try feedback.stepUntil(&participant, participant.remote_endpoints.getPtr(writer).?.whole_feedback.due_ns);
        const ack = try feedback.receive(socket, key);
        try std.testing.expect(ack == .ack);
        try std.testing.expectEqual(@as(i64, 3), ack.ack.sn_set.base.toI64());
        try std.testing.expectEqual(@as(u32, 0), ack.ack.sn_set.num_bits);
    } else if (mode == .fragmented) {
        var assembly: FragmentAssembly = .{
            .data = try std.testing.allocator.alloc(u8, 256),
            .bitmap = try std.testing.allocator.alloc(u8, 1),
            .sample_size = 256,
            .fragment_size = 64,
            .total_fragments = 4,
            .received_count = 1,
            .last_seen_ns = types.monotonicNanos(),
        };
        assembly.bitmap[0] = 0;
        _ = assembly.mark(0);
        try participant.fragments.put(std.testing.allocator, .{ .writer = writer, .sn = 1 }, assembly);
        try feedback.stepUntil(&participant, participant.remote_endpoints.getPtr(writer).?.whole_feedback.due_ns);
        const nack = try feedback.receive(socket, key);
        const ack = try feedback.receive(socket, key);
        try std.testing.expect(nack == .nack and ack == .ack);
        try std.testing.expectEqual(@as(i64, 1), nack.nack.sn.toI64());
        try std.testing.expect(nack.nack.fragment_set.contains(2));
        try std.testing.expectEqual(@as(i64, 1), ack.ack.sn_set.base.toI64());
        try std.testing.expectEqual(@as(u32, 0), ack.ack.sn_set.num_bits);
        try std.testing.expectEqual(@as(i64, 0), participant.remote_endpoints.getPtr(writer).?.whole_feedback.due_ns);
        return;
    } else {
        for (2..5) |count| {
            const due = participant.remote_endpoints.getPtr(writer).?.whole_feedback.due_ns;
            try std.testing.expect(due > 0);
            if (mode == .refresh and count == 3) {
                const saved = participant.remote_endpoints.getPtr(writer).?.whole_feedback;
                try announce(&participant, update, writer, dest, source, 2);
                const current = participant.remote_endpoints.getPtr(writer).?.whole_feedback;
                try std.testing.expectEqual(saved.base, current.base);
                try std.testing.expectEqual(saved.retries, current.retries);
                try std.testing.expectEqual(saved.due_ns, current.due_ns);
            }
            try feedback.stepUntil(&participant, due);
            const next = try feedback.receive(socket, key);
            try std.testing.expect(next == .ack);
            try std.testing.expectEqual(@as(i32, @intCast(count)), next.ack.count);
            try std.testing.expect(next.ack.sn_set.contains(types.SequenceNumber.fromI64(1)));
            try std.testing.expectEqual(@as(i64, 1), next.ack.sn_set.base.toI64());
        }
    }
    try std.testing.expectEqual(@as(i64, 0), participant.remote_endpoints.getPtr(writer).?.whole_feedback.due_ns);
    try feedback.stepUntil(&participant, types.monotonicNanos() + 100 * std.time.ns_per_ms);
    var buffer: [4096]u8 = undefined;
    try std.testing.expect(try socket.recvFrom(&buffer, null) == null);
}
