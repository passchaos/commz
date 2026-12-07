//! A failed SEDP replacement must preserve the live endpoint and its cache.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const sedp = @import("../../discovery/sedp.zig");

fn payload(writer: types.Guid) !std.ArrayList(u8) {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(std.testing.allocator);
    try sedp.writeEndpointData(std.testing.allocator, &bytes, .{
        .guid = writer,
        .participant_guid = types.Guid.init(writer.prefix, types.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/refresh-failure",
        .type_name = "Raw",
        .qos = .{ .reliability = .{ .kind = .reliable } },
        .unicast_locator = types.Locator.udpV4(.{ 127, 0, 0, 1 }, 12345),
    });
    return bytes;
}

fn announce(participant: anytype, comptime update: anytype, bytes: []const u8, writer: types.Guid, sn: i64) void {
    update(participant, wire.DataView{
        .flags = wire.Flag.endian | wire.Flag.data,
        .endian = .little,
        .reader_id = types.EntityId.sedp_publications_reader,
        .writer_id = types.EntityId.sedp_publications_writer,
        .sn = types.SequenceNumber.fromI64(sn),
        .inline_qos = null,
        .payload = bytes,
    }, .{ .ip = .{ 127, 0, 0, 1 }, .port = 12345 }, writer.prefix);
}

pub fn verify(comptime Participant: type, comptime update: anytype) !void {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var participant = try Participant.init(failing.allocator(), .{ .domain_id = 178, .interface_ip = .{ 127, 0, 0, 1 } });
    defer participant.deinit();
    defer failing.fail_index = std.math.maxInt(usize);
    const reader = try participant.createReader("ddsz/refresh-failure", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x73} ** 12 };
    const writer = types.Guid.init(prefix, types.EntityId.fromU32(0x103));
    var bytes = try payload(writer);
    defer bytes.deinit(std.testing.allocator);
    announce(&participant, update, bytes.items, writer, 1);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
    try std.testing.expect(participant.simpleLocalReaderLocked(reader));
    const endpoint = participant.remote_endpoints.getPtr(writer).?;
    const topic_ptr = endpoint.topic_name.ptr;
    const cache_ptr = endpoint.delivery_storage.items.ptr;
    const rx = try endpoint.ensureRx(failing.allocator());
    try std.testing.expect(rx.note(1));
    failing.fail_index = failing.alloc_index;
    announce(&participant, update, bytes.items, writer, 2);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(failing.has_induced_failure);
    const preserved = participant.remote_endpoints.getPtr(writer).?;
    try std.testing.expect(preserved.topic_name.ptr == topic_ptr);
    try std.testing.expect(preserved.rx == rx);
    try std.testing.expectEqualStrings("ddsz/refresh-failure", preserved.topic_name);
    try std.testing.expect(preserved.delivery_readers[0] == reader);
    try std.testing.expect(!rx.note(1));
    // A later successful refresh keeps the allocation and receive window.
    announce(&participant, update, bytes.items, writer, 3);
    try std.testing.expect(participant.simpleLocalReaderLocked(reader));
    try std.testing.expect(participant.remote_endpoints.getPtr(writer).?.delivery_storage.items.ptr == cache_ptr);
    try std.testing.expect(participant.remote_endpoints.getPtr(writer).?.rx == rx);
    const another = types.Guid.init(prefix, types.EntityId.fromU32(0x203));
    var new_bytes = try payload(another);
    defer new_bytes.deinit(std.testing.allocator);
    const before = participant.remote_endpoints.count();
    failing.fail_index = failing.alloc_index;
    failing.has_induced_failure = false;
    announce(&participant, update, new_bytes.items, another, 4);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(before, participant.remote_endpoints.count());
    try std.testing.expect(!participant.remote_endpoints.contains(another));
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
}
