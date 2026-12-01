//! Application ingress and listener-thread integration, with real discovery.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;

pub const Mode = enum { waiting, nonblocking };

fn match(writer: *ddsz.dds.participant.LocalWriter, reader: *ddsz.dds.participant.LocalReader) !void {
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) return;
        ddsz.transport.sleepMs(1);
    }
    return error.DiscoveryTimeout;
}

pub fn withoutEventThread(comptime makePayload: anytype) !void {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{ .domain_id = 190, .name = "app-poll-writer", .announce_interval_ms = 100, .lease_duration_ms = 3000, .spin_us = 200 });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{ .domain_id = 190, .name = "app-poll-reader", .announce_interval_ms = 100, .lease_duration_ms = 3000, .spin_us = 200, .app_thread_data_poll = true });
    defer p2.deinit();
    try p1.start();
    defer p1.stop();
    try p2.start();
    defer p2.stop();
    const topic = try std.fmt.allocPrint(std.testing.allocator, "ddsz/app-poll/{d}", .{std.os.linux.getpid()});
    defer std.testing.allocator.free(topic);
    const writer = try p1.createWriter(topic, "TestSample", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader(topic, "TestSample", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    defer p2.destroyReader(reader);
    try match(writer, reader);
    p2.stop();
    const payload = try makePayload(std.testing.allocator, 0x4150);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try std.testing.expect(reader.waitForData(2000));
    try std.testing.expect(p2.appPolledDatagrams() > 0);
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

pub fn callbacks(comptime makePayload: anytype, comptime mode: Mode) !void {
    const Context = struct {
        count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        thread: std.atomic.Value(std.Thread.Id) = std.atomic.Value(std.Thread.Id).init(0),
        fn notify(raw: ?*anyopaque, _: *ddsz.dds.participant.LocalReader) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.thread.store(std.Thread.getCurrentId(), .monotonic);
            _ = self.count.fetchAdd(1, .release);
        }
    };
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{ .domain_id = 191, .name = "app-poll-listener-writer", .announce_interval_ms = 100, .lease_duration_ms = 3000, .spin_us = 200 });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{ .domain_id = 191, .name = "app-poll-listener-reader", .announce_interval_ms = 100, .lease_duration_ms = 3000, .spin_us = 200, .app_thread_data_poll = true });
    defer p2.deinit();
    try p1.start();
    defer p1.stop();
    try p2.start();
    defer p2.stop();
    const topic = try std.fmt.allocPrint(std.testing.allocator, "ddsz/app-poll-listener/{s}/{d}", .{ @tagName(mode), std.os.linux.getpid() });
    defer std.testing.allocator.free(topic);
    const writer = try p1.createWriter(topic, "TestSample", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader(topic, "TestSample", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    defer p2.destroyReader(reader);
    var context: Context = .{};
    reader.setListener(.{ .context = &context, .on_data_available = Context.notify });
    try match(writer, reader);
    // Force reception on the application thread, then restart the reactor
    // to prove the deferred callback executes on a different thread.
    p2.stop();
    const payload = try makePayload(std.testing.allocator, 0x4c53);
    defer std.testing.allocator.free(payload);
    const buffer = try std.testing.allocator.alloc(u8, payload.len);
    defer std.testing.allocator.free(buffer);
    try writer.write(payload);
    if (mode == .waiting) {
        try std.testing.expect(reader.waitForData(2000));
    } else {
        var received = false;
        const deadline = types.monotonicNanos() + std.time.ns_per_s;
        while (types.monotonicNanos() < deadline) {
            if (reader.takeInto(buffer)) |sample| {
                try std.testing.expectEqualSlices(u8, payload, sample.payload);
                received = true;
                break;
            }
            std.atomic.spinLoopHint();
        }
        try std.testing.expect(received);
    }
    try std.testing.expect(p2.appPolledDatagrams() > 0);
    try std.testing.expectEqual(@as(u32, 0), context.count.load(.acquire));
    try p2.start();
    const deadline = types.monotonicNanos() + std.time.ns_per_s;
    while (context.count.load(.acquire) == 0 and types.monotonicNanos() < deadline) ddsz.transport.sleepMs(1);
    try std.testing.expect(context.count.load(.acquire) > 0);
    try std.testing.expect(context.thread.load(.monotonic) != std.Thread.getCurrentId());
    if (mode == .waiting) {
        const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqualSlices(u8, payload, sample.payload);
    }
}
