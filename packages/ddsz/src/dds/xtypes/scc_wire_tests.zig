const std = @import("std");
const d = @import("../../ddsz.zig");
const xt = d.dds.xtypes;
const clock = d.rtps.types;
const Node = d.AppendableNamed(struct { value: u32, peers: []const Node }, "scc::Node");
fn fixture(comptime kind: []const u8, comptime index: usize) []const u8 {
    return @embedFile("testdata/scc/9." ++ kind ++ "." ++ std.fmt.comptimePrint("{d}", .{index}) ++ ".bin");
}
fn digest(comptime kind: []const u8) [14]u8 {
    return @embedFile("testdata/scc/9." ++ kind ++ ".hash.bin").*;
}
fn send(gpa: std.mem.Allocator, socket: *d.transport.Socket, destination: d.transport.Address, prefix: d.GuidPrefix, reader: d.EntityId, writer: d.EntityId, sn: i64, payload: []const u8) !void {
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(gpa);
    var builder = try d.rtps.wire.Builder.init(gpa, &packet, prefix, .little);
    try builder.addData(reader, writer, d.SequenceNumber.fromI64(sn), null, payload, false);
    try socket.sendTo(destination, packet.items);
}

test "Complete SCC wire replies resolve a nine-member recursive type before delivery" {
    const gpa = std.testing.allocator;
    var source = try d.Participant.init(gpa, .{ .domain_id = 217, .announce_interval_ms = 10000, .lease_duration_ms = 30000 });
    defer source.deinit();
    var receiver = try d.Participant.init(gpa, .{ .domain_id = 217, .announce_interval_ms = 10000, .lease_duration_ms = 30000 });
    defer receiver.deinit();
    const discovery_deadline = clock.monotonicNanos() + 3 * std.time.ns_per_s;
    while (!source.participants.contains(receiver.guid_prefix) or !receiver.participants.contains(source.guid_prefix)) {
        if (clock.monotonicNanos() > discovery_deadline) return error.DiscoveryTimeout;
        try source.step(5);
        try receiver.step(5);
    }
    var reader = try d.TypedReader(Node).init(&receiver, "ddsz/scc-wire", "scc::Node", .{ .qos = .{
        .data_representation = 2,
        .reliability = .{ .kind = .best_effort },
        .type_consistency = .{ .force_type_validation = true, .prevent_type_widening = true },
    } });
    defer reader.deinit();
    var set = xt.TypeSet{ .count = 9 };
    inline for (0..9) |slot| {
        const index = if (slot == 8) 1 else slot + 2;
        const minimal = fixture("minimal", index);
        const complete = fixture("complete", index);
        @memcpy(set.minimal[slot].bytes[0..minimal.len], minimal);
        set.minimal[slot].len = minimal.len;
        @memcpy(set.complete[slot].bytes[0..complete.len], complete);
        set.complete[slot].len = complete.len;
        set.hashes[slot] = digest("minimal");
        set.complete_hashes[slot] = digest("complete");
        set.scc_recursive[slot] = true;
        set.scc_length[slot] = 9;
        set.scc_index[slot] = index;
    }
    const information = xt.typeInformationSet(&set);
    var discovery: std.ArrayList(u8) = .empty;
    defer discovery.deinit(gpa);
    const writer = d.EntityId.userWriter(31, false);
    try d.discovery.sedp.writeEndpointData(gpa, &discovery, .{
        .guid = d.Guid.init(source.guid_prefix, writer),
        .participant_guid = d.Guid.init(source.guid_prefix, d.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/scc-wire",
        .type_name = "scc::Loop9",
        .qos = .{ .data_representation = 2, .reliability = .{ .kind = .best_effort } },
        .type_information = information.slice(),
    });
    const meta = d.transport.Address{ .ip = receiver.local_ip, .port = receiver.ports.unicast_metatraffic };
    try send(gpa, &source.meta_uc, meta, source.guid_prefix, d.EntityId.sedp_publications_reader, d.EntityId.sedp_publications_writer, 1, discovery.items);
    try receiver.step(10);
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
    var pairs: [8]xt.TypeObjectPair = undefined;
    inline for (0..8) |i| pairs[i] = .{ .kind = xt.EK_COMPLETE, .hash = digest("complete"), .scc_length = 9, .scc_index = i + 2, .object = fixture("complete", i + 2) };
    const request = xt.TypeLookupRequest{ .encapsulation = .{ 0, 7, 0, 0 }, .request_id = .{0} ** 24 };
    // Eight members arrive before the root. The registry must remain empty.
    const first = xt.buildTypeLookupReply(request, &pairs);
    try send(gpa, &source.meta_uc, meta, source.guid_prefix, d.EntityId.fromU32(0x000301c4), d.EntityId.fromU32(0x000301c3), 1, first.slice());
    try receiver.step(10);
    try std.testing.expectEqual(@as(u64, 0), receiver.resolvedTypeCount());
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
    const last = xt.buildTypeLookupReply(request, &.{.{ .kind = xt.EK_COMPLETE, .hash = digest("complete"), .scc_length = 9, .scc_index = 1, .object = fixture("complete", 1) }});
    try send(gpa, &source.meta_uc, meta, source.guid_prefix, d.EntityId.fromU32(0x000301c4), d.EntityId.fromU32(0x000301c3), 2, last.slice());
    const match_deadline = clock.monotonicNanos() + std.time.ns_per_s;
    while (reader.matchedCount() == 0 and clock.monotonicNanos() < match_deadline) try receiver.step(5);
    try std.testing.expectEqual(@as(u64, 9), receiver.resolvedTypeCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    var encoder = try d.cdr.beginEncapsulated(gpa, &payload, .d_cdr2_le);
    try encoder.write(Node{ .value = .{ .value = 42, .peers = &.{} } });
    const user = d.transport.Address{ .ip = receiver.local_ip, .port = receiver.ports.unicast_user };
    try send(gpa, &source.user_uc, user, source.guid_prefix, reader.local.guid.entity, writer, 1, payload.items);
    const receive_deadline = clock.monotonicNanos() + std.time.ns_per_s;
    while (clock.monotonicNanos() < receive_deadline) {
        try receiver.step(5);
        if (try reader.takeAlloc(gpa)) |sample| {
            defer d.cdr.freeDecoded(Node, &sample, gpa);
            try std.testing.expectEqual(@as(u32, 42), sample.value.value);
            try std.testing.expectEqual(@as(usize, 0), sample.value.peers.len);
            return;
        }
    }
    return error.SampleTimeout;
}
