//! Shared UDP packet collection for sample and fragment feedback tests.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const security = @import("../security_endpoint.zig");

pub fn address(socket: transport.Socket) !transport.Address {
    var bound: std.os.linux.sockaddr.in = undefined;
    var len: std.os.linux.socklen_t = @sizeOf(@TypeOf(bound));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(socket.fd, @ptrCast(&bound), &len)));
    return transport.Address.v4(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, bound.port));
}

pub const Reply = union(enum) { ack: wire.AckNackView, nack: wire.NackFragView };

pub fn receive(socket: transport.Socket, key: ?security.KeyMaterial) !Reply {
    var buffer: [4096]u8 = undefined;
    const deadline = types.monotonicNanos() + 100 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        if (try socket.recvFrom(&buffer, null)) |n| {
            var message = try wire.Message.parse(buffer[0..n]);
            while (try message.next()) |sub| {
                if (sub.kind == .sec_prefix and key != null) {
                    const decoded = try security.decodeProtectedSubmessage(std.testing.allocator, &key.?, buffer[sub.offset..n], null);
                    defer std.testing.allocator.free(decoded.plaintext);
                    var inner: wire.Message = .{ .header = message.header, .datagram = decoded.plaintext, .pos = 0 };
                    while (try inner.next()) |plain| {
                        if (plain.kind == .acknack) return .{ .ack = try wire.AckNackView.parse(plain) };
                        if (plain.kind == .nack_frag) return .{ .nack = try wire.NackFragView.parse(plain) };
                    }
                }
                if (key != null and (sub.kind == .acknack or sub.kind == .nack_frag)) return error.UnprotectedFeedback;
                if (sub.kind == .acknack) return .{ .ack = try wire.AckNackView.parse(sub) };
                if (sub.kind == .nack_frag) return .{ .nack = try wire.NackFragView.parse(sub) };
            }
        }
        std.atomic.spinLoopHint();
    }
    return error.MissingFragmentFeedback;
}

pub fn stepUntil(participant: anytype, deadline: i64) !void {
    while (types.monotonicNanos() < deadline) try participant.step(10);
    try participant.step(0);
}
