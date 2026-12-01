//! Raw datagram regression checks for writer heartbeat transmission counts.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");

pub const Mode = enum { user, fragment, sedp, lookup_request, lookup_reply, server_spdp, request_ack, reply_ack };

fn receiveCount(socket: transport.Socket, mode: Mode) !i32 {
    var bytes: [4096]u8 = undefined;
    const deadline = types.monotonicNanos() + std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        if (try socket.recvFrom(&bytes, null)) |n| {
            var message = try wire.Message.parse(bytes[0..n]);
            while (try message.next()) |sub| {
                const ack = mode == .request_ack or mode == .reply_ack;
                if (ack and sub.kind == .acknack) return (try wire.AckNackView.parse(sub)).count;
                if (mode == .fragment and sub.kind == .heartbeat_frag) return (try wire.HeartbeatFragView.parse(sub)).count;
                if (!ack and mode != .fragment and sub.kind == .heartbeat) return (try wire.HeartbeatView.parse(sub)).count;
            }
        }
        std.atomic.spinLoopHint();
    }
    return error.MissingHeartbeatPacket;
}

pub fn verify(comptime Participant: type, comptime emit: anytype, mode: Mode) !void {
    var observer = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer observer.close();
    var bound: std.os.linux.sockaddr.in = undefined;
    var bound_len: std.os.linux.socklen_t = @sizeOf(@TypeOf(bound));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(observer.fd, @ptrCast(&bound), &bound_len)));
    const dest = transport.Address.v4(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, bound.port));

    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 219,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const writer = try participant.createWriter("ddsz/heartbeat-emission", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    // A 64-bit sample sequence must neither seed nor saturate the 32-bit
    // heartbeat count. Leave it unchanged across both transmissions.
    writer.next_sn = @as(i64, std.math.maxInt(i32)) + 17;
    try emit(&participant, writer, dest, mode);
    const first = try receiveCount(observer, mode);
    try emit(&participant, writer, dest, mode);
    const second = try receiveCount(observer, mode);
    if (first != 1 or second != 2) std.debug.print("heartbeat emission {s}: unchanged sequence produced counts {d}, {d}\n", .{ @tagName(mode), first, second });
    try std.testing.expectEqual(@as(i32, 1), first);
    try std.testing.expectEqual(@as(i32, 2), second);

    if (mode == .user) {
        writer.heartbeat_count = std.math.maxInt(i32);
        try emit(&participant, writer, dest, mode);
        try std.testing.expectEqual(std.math.minInt(i32), try receiveCount(observer, mode));
    }
}
