//! Reversed prepared serials must still produce ordered RTPS feedback.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const transport = @import("../../transport/socket.zig");
const security = @import("../security_endpoint.zig");
const wire = @import("feedback_wire_tests.zig");

pub fn verify(comptime Participant: type, comptime send: anytype, comptime wrap: bool, comptime protect: bool) !void {
    var socket = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer socket.close();
    const destination = try wire.address(socket);
    var participant = try Participant.init(std.testing.allocator, .{ .domain_id = 181, .interface_ip = .{ 127, 0, 0, 1 } });
    defer participant.deinit();
    const reader = try participant.createReader("ddsz/feedback-serial", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x76} ** 12 };
    const writer = types.Guid.init(prefix, types.EntityId.userWriter(1, false));
    const first: i32 = if (wrap) std.math.maxInt(i32) else 2;
    try participant.remote_endpoints.put(std.testing.allocator, writer, .{
        .guid = writer,
        .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
        .kind = .writer,
        .topic_name = try std.testing.allocator.dupe(u8, "ddsz/feedback-serial"),
        .type_name = try std.testing.allocator.dupe(u8, "Raw"),
        .reliability = .reliable,
        .durability = .volatile_,
        .history_depth = 1,
        .nack_frag_count = first,
    });
    var key: ?security.KeyMaterial = null;
    if (protect) {
        var random = std.Random.DefaultPrng.init(0x76);
        reader.security = security.ReaderState.init(random.random(), 47, true);
        key = reader.security.?.material;
    }
    var fragments: types.FragmentNumberSet = .{ .base = 1 };
    fragments.add(2);
    // A later prepared request reaches the send lock before an earlier one.
    try send(&participant, destination, prefix, reader.guid.entity, writer.entity, types.SequenceNumber.fromI64(1), &fragments, first, key);
    const initial = try wire.receive(socket, key);
    try std.testing.expect(initial == .nack);
    try std.testing.expectEqual(first, initial.nack.count);
    try send(&participant, destination, prefix, reader.guid.entity, writer.entity, types.SequenceNumber.fromI64(2), &fragments, first - 1, key);
    const reordered = try wire.receive(socket, key);
    try std.testing.expect(reordered == .nack);
    try std.testing.expectEqual(first +% 1, reordered.nack.count);
    try std.testing.expectEqual(@as(i64, 2), reordered.nack.sn.toI64());
    // Repeating an already emitted candidate also needs a fresh wire serial.
    try send(&participant, destination, prefix, reader.guid.entity, writer.entity, types.SequenceNumber.fromI64(3), &fragments, first +% 1, key);
    const repeated = try wire.receive(socket, key);
    try std.testing.expect(repeated == .nack);
    try std.testing.expectEqual(first +% 2, repeated.nack.count);
    try std.testing.expectEqual(@as(i64, 3), repeated.nack.sn.toI64());
}
