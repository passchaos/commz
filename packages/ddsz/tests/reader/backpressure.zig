//! Reliable write progress when applications drive both participants.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;

test "history backpressure receives queued ACKs without a reactor" {
    const gpa = std.testing.allocator;
    var sender = try ddsz.Participant.init(gpa, .{ .domain_id = 179, .announce_interval_ms = 100 });
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(gpa, .{ .domain_id = 179, .announce_interval_ms = 100 });
    defer receiver.deinit();
    const writer = try sender.createWriter("history/no-reactor", "Raw", .{ .qos = .{
        .reliability = .{ .kind = .reliable, .max_blocking_time = types.Duration.fromMillis(200) },
        .history = .{ .kind = .keep_last, .depth = 1 },
    } });
    const reader = try receiver.createReader("history/no-reactor", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try sender.step(1);
        try receiver.step(1);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try writer.write("one!");
    try receiver.step(0);
    const first = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(first.payload);
    try std.testing.expectEqualStrings("one!", first.payload);
    // The ACK is on sender's UDP socket, not its history-space eventfd.
    // No sender step runs between the first write and the blocked second one.
    try std.testing.expect(!sender.reactorRunning());
    try std.testing.expectEqual(@as(i64, 0), writer.matched.items[0].acked_through);
    try writer.write("two!");
    try receiver.step(0);
    const second = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(second.payload);
    try std.testing.expectEqualStrings("two!", second.payload);
}

test "history backpressure retries heartbeat before the write deadline" {
    const gpa = std.testing.allocator;
    var sender = try ddsz.Participant.init(gpa, .{ .domain_id = 178, .announce_interval_ms = 100 });
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(gpa, .{ .domain_id = 178, .announce_interval_ms = 100 });
    defer receiver.deinit();
    const writer = try sender.createWriter("history/lost-ack", "Raw", .{ .qos = .{
        .reliability = .{ .kind = .reliable, .max_blocking_time = types.Duration.fromMillis(200) },
        .history = .{ .kind = .keep_last, .depth = 1 },
    } });
    const reader = try receiver.createReader("history/lost-ack", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try sender.step(1);
        try receiver.step(1);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    var blackhole = try ddsz.transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer blackhole.close();
    var storage: std.os.linux.sockaddr.storage = undefined;
    var address_len: std.os.linux.socklen_t = @sizeOf(@TypeOf(storage));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(blackhole.fd, @ptrCast(&storage), &address_len)));
    const drop_address = ddsz.transport.fromSockaddr(&storage);
    const endpoint = receiver.remote_endpoints.getPtr(writer.guid) orelse return error.NoMatch;
    const actual_locator = endpoint.unicast;
    endpoint.unicast = types.Locator.udpV4(drop_address.ip, drop_address.port);
    try writer.write("one!");
    try receiver.step(0);
    var packet: [512]u8 = undefined;
    const dropped = (try blackhole.recvFrom(&packet, null)) orelse return error.NoDroppedAck;
    try std.testing.expect(dropped >= 20);
    try std.testing.expectEqualStrings("RTPS", packet[0..4]);
    try std.testing.expectEqual(@as(i64, 0), writer.matched.items[0].acked_through);
    endpoint.unicast = actual_locator;
    // Only a new heartbeat should trigger the replacement ACK.
    endpoint.pending_ack_ns = 0;
    endpoint.ack_deferred = false;
    endpoint.last_ack_ns = types.monotonicNanos();
    const heartbeats_before = writer.heartbeat_count;
    var stop = std.atomic.Value(bool).init(false);
    const Pump = struct {
        fn run(participant: *ddsz.Participant, stopped: *std.atomic.Value(bool)) void {
            while (!stopped.load(.acquire)) participant.step(1) catch return;
        }
    };
    const thread = try std.Thread.spawn(.{}, Pump.run, .{ &receiver, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    try writer.write("two!");
    try std.testing.expect(writer.heartbeat_count > heartbeats_before);
}
