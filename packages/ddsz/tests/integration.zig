const std = @import("std");
comptime {
    _ = @import("reader/local_ipc.zig");
    _ = @import("reader/lifecycle.zig");
    _ = @import("reader/restart.zig");
    _ = @import("reader/wakeup.zig");
    _ = @import("reader/backpressure.zig");
    _ = @import("reader/batch.zig");
    _ = @import("reader/generation.zig");
    _ = @import("reader/generation_exhaustion.zig");
    _ = @import("reader/generation_process.zig");
}
const ddsz = @import("ddsz");

test {
    _ = @import("collection_profile.zig");
}

const cdr = ddsz.cdr;
const types = ddsz.rtps.types;

fn pump(a: *ddsz.Participant, b: *ddsz.Participant, deadline: i64) !void {
    while (types.monotonicNanos() < deadline) {
        try a.step(5);
        try b.step(5);
    }
}

fn pumpUntilDiscovered(a: *ddsz.Participant, b: *ddsz.Participant, timeout_ms: u64) !void {
    const deadline = types.monotonicNanos() + @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try a.step(5);
        try b.step(5);
        if (a.participantCount() > 0 and b.participantCount() > 0) return;
    }
    return error.DiscoveryTimeout;
}

fn pumpUntilMatched(writer: *ddsz.dds.participant.LocalWriter, reader: *ddsz.dds.participant.LocalReader, a: *ddsz.Participant, b: *ddsz.Participant, timeout_ms: u64) !void {
    const deadline = types.monotonicNanos() + @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try a.step(5);
        try b.step(5);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) return;
    }
    return error.MatchTimeout;
}

fn pumpOne(a: *ddsz.Participant, timeout_ms: u64) !void {
    const deadline = types.monotonicNanos() + @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) try a.step(5);
}

fn makePayload(gpa: std.mem.Allocator, value: u32) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var enc = try cdr.beginEncapsulated(gpa, &buf, .cdr_le);
    try enc.write(value);
    return buf.toOwnedSlice(gpa);
}

fn decodePayload(gpa: std.mem.Allocator, payload: []const u8) !u32 {
    _ = gpa;
    const hdr = try cdr.parseEncapsulation(payload);
    var dec = cdr.Decoder.init(payload[cdr.ENCAPSULATION_SIZE..], hdr.representation.endian());
    return dec.readU32();
}

test "two participants exchange best-effort data" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 88,
        .name = "be-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 88,
        .name = "be-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/test", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/test", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0x11223344);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x11223344), try decodePayload(std.testing.allocator, received.?.payload));
    try std.testing.expect(received.?.timestamp.seconds > 0);
}

test "takeInto borrows a caller buffer" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 219,
        .name = "takeinto-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 219,
        .name = "takeinto-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/takeinto", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/takeinto", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0x55667788);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    var buf: [64]u8 = undefined;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.takeInto(&buf);
    }
    try std.testing.expect(received != null);
    try std.testing.expectEqual(@intFromPtr(&buf[0]), @intFromPtr(received.?.payload.ptr));
    try std.testing.expectEqual(@as(u32, 0x55667788), try decodePayload(std.testing.allocator, received.?.payload));
    try std.testing.expect(reader.takeInto(&buf) == null);
}

test "two participants exchange reliable data" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 89,
        .name = "rel-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 89,
        .name = "rel-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/reliable", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    const reader = try p2.createReader("ddsz/reliable", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0xdeadbeef);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), try decodePayload(std.testing.allocator, received.?.payload));

    // Reliable writer must be able to answer ACKNACKs for retransmission.
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expect(writer.matched.items.len > 0);
}

test "best-effort writer does not match reliable reader" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 90,
        .name = "mismatch-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 90,
        .name = "mismatch-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/mismatch", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/mismatch", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });

    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 0), reader.matched.items.len);
}

fn makeLargePayload(gpa: std.mem.Allocator, size: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var enc = try cdr.beginEncapsulated(gpa, &buf, .cdr_le);
    try enc.writeU32(@intCast(size));
    try buf.ensureUnusedCapacity(gpa, size);
    var i: usize = 0;
    while (i < size) : (i += 1) {
        try buf.append(gpa, @intCast(i & 0xff));
    }
    return buf.toOwnedSlice(gpa);
}

fn verifyLargePayload(payload: []const u8, size: usize) !void {
    const hdr = try cdr.parseEncapsulation(payload);
    var dec = cdr.Decoder.init(payload[cdr.ENCAPSULATION_SIZE..], hdr.representation.endian());
    try std.testing.expectEqual(@as(u32, @intCast(size)), try dec.readU32());
    const bytes = payload[cdr.ENCAPSULATION_SIZE + 4 ..];
    try std.testing.expectEqual(size, bytes.len);
    var i: usize = 0;
    while (i < size) : (i += 1) {
        if (bytes[i] != @as(u8, @intCast(i & 0xff))) return error.PayloadMismatch;
    }
}

test "large sample fragmentation best-effort" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 91,
        .name = "frag-be-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 91,
        .name = "frag-be-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/frag", "LargeSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .resource_limits = .{ .max_samples = 16, .max_instances = 1, .max_samples_per_instance = 16 } },
    });
    const reader = try p2.createReader("ddsz/frag", "LargeSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .resource_limits = .{ .max_samples = 16, .max_instances = 1, .max_samples_per_instance = 16 } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const size: usize = 100_000;
    const payload = try makeLargePayload(std.testing.allocator, size);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try verifyLargePayload(received.?.payload, size);
}

test "large sample fragmentation reliable" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 92,
        .name = "frag-rel-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 92,
        .name = "frag-rel-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/frag-rel", "LargeSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 4 }, .resource_limits = .{ .max_samples = 16, .max_instances = 1, .max_samples_per_instance = 16 } },
    });
    const reader = try p2.createReader("ddsz/frag-rel", "LargeSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 4 }, .resource_limits = .{ .max_samples = 16, .max_instances = 1, .max_samples_per_instance = 16 } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const size: usize = 200_000;
    const payload = try makeLargePayload(std.testing.allocator, size);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try verifyLargePayload(received.?.payload, size);
}

test "transient-local history is replayed to a late joiner" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 93,
        .name = "tl-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 93,
        .name = "tl-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/tl", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    const payloads = [_]u32{ 11, 22, 33 };
    for (payloads) |value| {
        const payload = try makePayload(std.testing.allocator, value);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }

    const reader = try p2.createReader("ddsz/tl", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    var values: [3]u32 = undefined;
    var count: usize = 0;
    while (types.monotonicNanos() < deadline and count < values.len) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            defer std.testing.allocator.free(sample.payload);
            values[count] = try decodePayload(std.testing.allocator, sample.payload);
            count += 1;
            if (count == values.len) break;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualSlices(u32, &payloads, &values);
}

test "late reader matches across a many-topic domain" {
    const allocator = std.testing.allocator;
    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 231,
        .name = "scale-late-writers",
        .announce_interval_ms = 50,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 231,
        .name = "scale-late-readers",
        .announce_interval_ms = 50,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    const count = 200;
    var writers: [count]*ddsz.dds.participant.LocalWriter = undefined;
    var readers: [count]*ddsz.dds.participant.LocalReader = undefined;
    var topic_buf: [64]u8 = undefined;
    for (0..count) |i| {
        const topic = try std.fmt.bufPrint(&topic_buf, "ddsz/scale-late/{d}", .{i});
        writers[i] = try p1.createWriter(topic, "LateSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        readers[i] = try p2.createReader(topic, "LateSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
    }

    const match_deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(2);
        try p2.step(2);
        var all = true;
        for (0..count) |i| {
            if (writers[i].matched.items.len == 0 or readers[i].matched.items.len == 0) {
                all = false;
                break;
            }
        }
        if (all) break;
    }
    for (0..count) |i| {
        try std.testing.expect(writers[i].matched.items.len > 0);
        try std.testing.expect(readers[i].matched.items.len > 0);
    }

    var p3 = try ddsz.Participant.init(allocator, .{
        .domain_id = 231,
        .name = "scale-late-joiner",
        .announce_interval_ms = 50,
        .lease_duration_ms = 3000,
    });
    defer p3.deinit();
    const late_reader = try p3.createReader("ddsz/scale-late/0", "LateSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });

    const late_deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    var writer_saw_late = false;
    while (types.monotonicNanos() < late_deadline) {
        try p1.step(2);
        try p2.step(2);
        try p3.step(2);
        for (writers[0].matched.items) |entry| {
            if (entry.guid.eql(late_reader.guid)) {
                writer_saw_late = true;
                break;
            }
        }
        if (writer_saw_late and late_reader.matched.items.len > 0) break;
    }
    try std.testing.expect(late_reader.matched.items.len > 0);
    try std.testing.expect(writer_saw_late);

    const payload = try makePayload(allocator, 7);
    defer allocator.free(payload);
    try writers[0].write(payload);
    const recv_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    var received = false;
    while (types.monotonicNanos() < recv_deadline and !received) {
        try p1.step(2);
        try p2.step(2);
        try p3.step(2);
        if (late_reader.take(allocator)) |sample| {
            allocator.free(sample.payload);
            received = true;
        }
    }
    try std.testing.expect(received);
}

test "SEDP history retains unacknowledged announcements beyond the limit" {
    const allocator = std.testing.allocator;
    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 231,
        .name = "hist-pin-writers",
        .announce_interval_ms = 50,
        .lease_duration_ms = 3000,
        .sedp_history_limit = 32,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 231,
        .name = "hist-pin-readers",
        .announce_interval_ms = 50,
        .lease_duration_ms = 3000,
        .sedp_history_limit = 32,
    });
    defer p2.deinit();

    // Create the whole burst before either participant runs, so every
    // announcement is appended while the peer watermark is still zero.
    const count = 80;
    var writers: [count]*ddsz.dds.participant.LocalWriter = undefined;
    var readers: [count]*ddsz.dds.participant.LocalReader = undefined;
    var topic_buf: [64]u8 = undefined;
    for (0..count) |i| {
        const topic = try std.fmt.bufPrint(&topic_buf, "ddsz/hist-pin/{d}", .{i});
        writers[i] = try p1.createWriter(topic, "PinSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        readers[i] = try p2.createReader(topic, "PinSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
    }

    const deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(2);
        try p2.step(2);
        var all = true;
        for (0..count) |i| {
            if (writers[i].matched.items.len == 0 or readers[i].matched.items.len == 0) {
                all = false;
                break;
            }
        }
        if (all) break;
    }
    for (0..count) |i| {
        try std.testing.expect(writers[i].matched.items.len > 0);
        try std.testing.expect(readers[i].matched.items.len > 0);
    }
}

test "reliable writer serves two readers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 94,
        .name = "multi-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 94,
        .name = "multi-reader-1",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    var p3 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 94,
        .name = "multi-reader-2",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p3.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);
    try pumpUntilDiscovered(&p1, &p3, 3000);

    const writer = try p1.createWriter("ddsz/multi", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    const reader1 = try p2.createReader("ddsz/multi", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    const reader2 = try p3.createReader("ddsz/multi", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        try p3.step(5);
        if (writer.matched.items.len == 2 and reader1.matched.items.len == 1 and reader2.matched.items.len == 1) break;
    }
    try std.testing.expectEqual(@as(usize, 2), writer.matched.items.len);

    var i: u32 = 0;
    while (i < 5) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }

    var received1: usize = 0;
    var received2: usize = 0;
    const recv_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and (received1 < 5 or received2 < 5)) {
        try p1.step(5);
        try p2.step(5);
        try p3.step(5);
        while (reader1.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            received1 += 1;
        }
        while (reader2.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            received2 += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 5), received1);
    try std.testing.expectEqual(@as(usize, 5), received2);
}

test "best-effort burst delivers every sample" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 95,
        .name = "burst-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 95,
        .name = "burst-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/burst", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .resource_limits = .{ .max_samples = 1000, .max_instances = 1, .max_samples_per_instance = 1000 } },
    });
    const reader = try p2.createReader("ddsz/burst", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .resource_limits = .{ .max_samples = 1000, .max_instances = 1, .max_samples_per_instance = 1000 } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }

    var count: usize = 0;
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count < 100) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 100), count);
}

test "keyed samples track instance lifecycle" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 96,
        .name = "keyed-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 96,
        .name = "keyed-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/keyed", "KeyedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    const reader = try p2.createReader("ddsz/keyed", "KeyedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    var key_hash: [16]u8 = undefined;
    for (&key_hash, 0..) |*byte, i| byte.* = @intCast(i + 1);

    const payload = try makePayload(std.testing.allocator, 0x55aa55aa);
    defer std.testing.allocator.free(payload);
    try writer.writeKeyed(payload, key_hash);

    var samples: [3]ddsz.dds.participant.ReceivedSample = undefined;
    var count: usize = 0;
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count < 1) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            samples[count] = sample;
            count += 1;
            if (count == 1) break;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(samples[0].valid);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.alive, samples[0].instance_state);
    try std.testing.expect(samples[0].key_hash != null);
    try std.testing.expectEqualSlices(u8, &key_hash, &samples[0].key_hash.?);
    std.testing.allocator.free(samples[0].payload);

    const key_payload = [_]u8{ 9, 8, 7, 6 };
    try writer.writeDispose(&key_payload, key_hash);
    try writer.writeUnregister(&key_payload, key_hash);

    var states: [2]ddsz.dds.participant.ReceivedSample = undefined;
    count = 0;
    const state_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < state_deadline and count < 2) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            states[count] = sample;
            count += 1;
            if (count == 2) break;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(!states[0].valid);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.disposed, states[0].instance_state);
    try std.testing.expect(!states[1].valid);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.unregistered, states[1].instance_state);
    std.testing.allocator.free(states[0].payload);
    std.testing.allocator.free(states[1].payload);
    // The instance was dead and all its samples were taken, so the reader
    // forgets it entirely.
    try std.testing.expect(reader.instanceState(key_hash) == null);
}

test "partition QoS gates endpoint matching" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 97,
        .name = "partition-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 97,
        .name = "partition-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/partition", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "alpha,gamma" },
    });
    const beta_reader = try p2.createReader("ddsz/partition", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "beta" },
    });

    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 0), beta_reader.matched.items.len);

    const alpha_reader = try p2.createReader("ddsz/partition", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "gamma" },
    });
    const wildcard_reader = try p2.createReader("ddsz/partition", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "*" },
    });
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matched.items.len == 2 and alpha_reader.matched.items.len == 1 and wildcard_reader.matched.items.len == 1) break;
    }
    try std.testing.expectEqual(@as(usize, 2), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), alpha_reader.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), wildcard_reader.matched.items.len);

    const payload = try makePayload(std.testing.allocator, 0xabcd);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    var alpha_received = false;
    var wildcard_received = false;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and !(alpha_received and wildcard_received)) {
        try p1.step(5);
        try p2.step(5);
        while (alpha_reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            alpha_received = true;
        }
        while (wildcard_reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            wildcard_received = true;
        }
    }
    try std.testing.expect(alpha_received);
    try std.testing.expect(wildcard_received);
}

test "lifespan prunes expired writer history" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 98,
        .name = "lifespan-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();

    const writer = try p1.createWriter("ddsz/lifespan", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .lifespan = ddsz.Duration.fromMillis(50),
        },
    });
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    try std.testing.expectEqual(@as(usize, 3), writer.history.items.len);

    const deadline = types.monotonicNanos() + 300 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p1.step(10);
        if (writer.history.items.len == 0) break;
        ddsz.transport.sleepMs(5);
    }
    try std.testing.expectEqual(@as(usize, 0), writer.history.items.len);
}

test "deadline missed is detected on writer and reader" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 99,
        .name = "deadline-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 99,
        .name = "deadline-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/deadline", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .deadline = ddsz.Duration.fromMillis(50),
        },
    });
    const reader = try p2.createReader("ddsz/deadline", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .deadline = ddsz.Duration.fromMillis(50),
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 1);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 300 * std.time.ns_per_ms;
    var received = false;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            received = true;
        }
    }
    try std.testing.expect(received);
    try std.testing.expect(reader.deadlineMissedCount() >= 1);
    try std.testing.expect(writer.deadlineMissedCount() >= 1);
}

test "keyed deadline is enforced per instance" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 173,
        .name = "keyed-deadline-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 173,
        .name = "keyed-deadline-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/keyed-deadline", "KeyedDeadlineSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .deadline = ddsz.Duration.fromMillis(200),
        },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).initWithKeyFields(&p2, "ddsz/keyed-deadline", "KeyedDeadlineSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .deadline = ddsz.Duration.fromMillis(200),
        },
    }, &.{"id"});
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const h1 = try writer.keyHash(.{ .id = 1, .value = 0 });
    const h2 = try writer.keyHash(.{ .id = 2, .value = 0 });
    try writer.writeKeyed(.{ .id = 1, .value = 10 });
    try writer.writeKeyed(.{ .id = 2, .value = 20 });
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);

    // Both instances stop producing; DEADLINE applies per instance, so each
    // one misses independently.
    const deadline = types.monotonicNanos() + 800 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
    }

    const writer_status = writer.local().readStatus();
    try std.testing.expect(writer_status.offered_deadline_missed.total_count >= 2);
    const writer_handle = writer_status.offered_deadline_missed.last_instance_handle;
    try std.testing.expect(std.mem.eql(u8, &writer_handle, &h1) or std.mem.eql(u8, &writer_handle, &h2));

    const reader_status = reader.local.readStatus();
    try std.testing.expect(reader_status.requested_deadline_missed.total_count >= 2);
    const reader_handle = reader_status.requested_deadline_missed.last_instance_handle;
    try std.testing.expect(std.mem.eql(u8, &reader_handle, &h1) or std.mem.eql(u8, &reader_handle, &h2));
}

test "exclusive ownership delivers only the strongest writer" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 100,
        .name = "ownership-writers",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 100,
        .name = "ownership-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const low = try p1.createWriter("ddsz/ownership", "KeyedSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .ownership = .exclusive,
            .ownership_strength = 10,
        },
        .with_key = true,
    });
    const high = try p1.createWriter("ddsz/ownership", "KeyedSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .ownership = .exclusive,
            .ownership_strength = 20,
        },
        .with_key = true,
    });
    const reader = try p2.createReader("ddsz/ownership", "KeyedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .ownership = .exclusive },
        .with_key = true,
    });

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (low.matched.items.len == 1 and high.matched.items.len == 1 and reader.matched.items.len == 2) break;
    }
    try std.testing.expectEqual(@as(usize, 1), low.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), high.matched.items.len);
    try std.testing.expectEqual(@as(usize, 2), reader.matched.items.len);

    var key_hash: [16]u8 = undefined;
    for (&key_hash, 0..) |*byte, i| byte.* = @intCast(i + 0x40);

    const value1 = try makePayload(std.testing.allocator, 1);
    defer std.testing.allocator.free(value1);
    try low.writeKeyed(value1, key_hash);

    var count: usize = 0;
    var deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count == 0) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);

    const value2 = try makePayload(std.testing.allocator, 2);
    defer std.testing.allocator.free(value2);
    try high.writeKeyed(value2, key_hash);
    count = 0;
    deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count == 0) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);

    const value3 = try makePayload(std.testing.allocator, 3);
    defer std.testing.allocator.free(value3);
    try low.writeKeyed(value3, key_hash);
    count = 0;
    deadline = types.monotonicNanos() + 500 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), count);
}

test "time-based filter rate-limits keyed samples" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 101,
        .name = "tbf-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 101,
        .name = "tbf-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/tbf", "KeyedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    const reader = try p2.createReader("ddsz/tbf", "KeyedSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .time_based_filter = ddsz.Duration.fromMillis(100),
        },
        .with_key = true,
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    var key_hash: [16]u8 = undefined;
    for (&key_hash, 0..) |*byte, i| byte.* = @intCast(i + 0x20);

    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.writeKeyed(payload, key_hash);
    }

    var count: usize = 0;
    const first_deadline = types.monotonicNanos() + 300 * std.time.ns_per_ms;
    while (types.monotonicNanos() < first_deadline) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);

    ddsz.transport.sleepMs(120);
    const payload = try makePayload(std.testing.allocator, 99);
    defer std.testing.allocator.free(payload);
    try writer.writeKeyed(payload, key_hash);

    count = 0;
    const second_deadline = types.monotonicNanos() + 300 * std.time.ns_per_ms;
    while (types.monotonicNanos() < second_deadline) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "source destination order drops older keyed samples" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 102,
        .name = "order-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 102,
        .name = "order-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/order", "KeyedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .destination_order = .source },
        .with_key = true,
    });
    const reader = try p2.createReader("ddsz/order", "KeyedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .destination_order = .source },
        .with_key = true,
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    var key_hash: [16]u8 = undefined;
    for (&key_hash, 0..) |*byte, i| byte.* = @intCast(i + 0x60);

    const value2 = try makePayload(std.testing.allocator, 2);
    defer std.testing.allocator.free(value2);
    writer.setSourceTimestamp(.{ .seconds = 200, .fraction = 0 });
    try writer.writeKeyed(value2, key_hash);

    var count: usize = 0;
    var deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count == 0) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);

    const value1 = try makePayload(std.testing.allocator, 1);
    defer std.testing.allocator.free(value1);
    writer.setSourceTimestamp(.{ .seconds = 100, .fraction = 0 });
    try writer.writeKeyed(value1, key_hash);
    count = 0;
    deadline = types.monotonicNanos() + 300 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), count);

    const value3 = try makePayload(std.testing.allocator, 3);
    defer std.testing.allocator.free(value3);
    writer.setSourceTimestamp(.{ .seconds = 300, .fraction = 0 });
    try writer.writeKeyed(value3, key_hash);
    count = 0;
    deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count == 0) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "participant lease expiry removes endpoints and reports liveliness" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 103,
        .name = "expiry-writer",
        .announce_interval_ms = 5000,
        .lease_duration_ms = 200,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 103,
        .name = "expiry-reader",
        .announce_interval_ms = 5000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 2000);

    const writer = try p1.createWriter("ddsz/expiry", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/expiry", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 2000);
    try std.testing.expectEqual(@as(usize, 1), reader.matched.items.len);

    const deadline = types.monotonicNanos() + 800 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline and reader.matched.items.len != 0) {
        try p1.step(10);
        try p2.step(10);
    }
    try std.testing.expectEqual(@as(usize, 0), reader.matched.items.len);
    try std.testing.expect(reader.livelinessChangedCount() >= 1);
}

test "reliable delivery recovers from injected packet loss" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 104,
        .name = "loss-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .drop_every_n = 3,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 104,
        .name = "loss-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .drop_every_n = 3,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/loss", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 64 },
            .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
        },
    });
    const reader = try p2.createReader("ddsz/loss", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 64 },
            .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const total: u32 = 20;
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }

    var seen = [_]bool{false} ** 20;
    var count: usize = 0;
    const deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count < total) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            const value = try decodePayload(std.testing.allocator, sample.payload);
            std.testing.allocator.free(sample.payload);
            if (value < total and !seen[value]) {
                seen[value] = true;
                count += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, total), count);
    for (seen) |present| try std.testing.expect(present);
}

test "XCDR2 typed writer and reader" {
    const Sample = struct {
        tag: u8,
        value: u64,
    };
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 105,
        .name = "xcdr2-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 105,
        .name = "xcdr2-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(Sample).init(&p1, "ddsz/xcdr2", "Xcdr2Sample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .data_representation = 2,
        },
    });
    defer writer.deinit();
    var v1_reader = try ddsz.TypedReader(Sample).init(&p2, "ddsz/xcdr2", "Xcdr2Sample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    var v2_reader = try ddsz.TypedReader(Sample).init(&p2, "ddsz/xcdr2", "Xcdr2Sample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .data_representation = 2,
        },
    });

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matchedCount() > 0 and v2_reader.matchedCount() > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 1), v2_reader.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), v1_reader.matchedCount());

    try writer.write(.{ .tag = 7, .value = 0x1122334455667788 });
    var value: Sample = undefined;
    var got = false;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and !got) {
        try p1.step(5);
        try p2.step(5);
        got = try v2_reader.take(&value);
    }
    try std.testing.expect(got);
    try std.testing.expectEqual(@as(u8, 7), value.tag);
    try std.testing.expectEqual(@as(u64, 0x1122334455667788), value.value);
}

test "XTypes primitive widening widens a typed reader" {
    const WriterSample = struct { value: i8, tag: u32 };
    const ReaderSample = struct { value: i16, tag: u64 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 198,
        .name = "widen-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 198,
        .name = "widen-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(WriterSample).init(&p1, "ddsz/widen", "WidenSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(ReaderSample).init(&p2, "ddsz/widen", "WidenSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    try writer.write(.{ .value = -5, .tag = 7 });
    var value: ReaderSample = undefined;
    var got = false;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and !got) {
        try p1.step(5);
        try p2.step(5);
        got = try reader.take(&value);
    }
    try std.testing.expect(got);
    try std.testing.expectEqual(@as(i16, -5), value.value);
    try std.testing.expectEqual(@as(u64, 7), value.tag);
}

test "XTypes primitive widening rejects narrowing" {
    const WriterSample = struct { value: i16 };
    const ReaderSample = struct { value: i8 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 199,
        .name = "narrow-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 199,
        .name = "narrow-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(WriterSample).init(&p1, "ddsz/narrow", "NarrowSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(ReaderSample).init(&p2, "ddsz/narrow", "NarrowSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 0), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
}

test "XTypes primitive widening requires the peer capability" {
    const WriterSample = struct { value: i8 };
    const ReaderSample = struct { value: i16 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 200,
        .name = "no-capability-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .allow_primitive_widening = false,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 200,
        .name = "capability-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(WriterSample).init(&p1, "ddsz/no-capability", "NoCapabilitySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(ReaderSample).init(&p2, "ddsz/no-capability", "NoCapabilitySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 0), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
}

test "XTypes primitive widening runs before content filters" {
    const WriterSample = struct { value: i8 };
    const ReaderSample = struct { value: i16 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 201,
        .name = "widen-filter-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 201,
        .name = "widen-filter-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var owned = (try ddsz.dds.xtypes.buildOwned(std.testing.allocator, WriterSample, &.{}, "WidenFilterSample")) orelse
        return error.UnsupportedType;
    defer owned.deinit(std.testing.allocator);
    const writer = try p1.createWriter("ddsz/widen-filter", "WidenFilterSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .type_info = owned.registration(),
    });
    defer p1.destroyWriter(writer);
    var reader = try ddsz.TypedReader(ReaderSample).initFiltered(
        &p2,
        "ddsz/widen-filter",
        "WidenFilterSample",
        .{ .qos = .{ .reliability = .{ .kind = .best_effort } } },
        "value >= 0",
    );
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    for ([_]i8{ -5, 5 }) |value| {
        buf.clearRetainingCapacity();
        var enc = try cdr.beginEncapsulated(std.testing.allocator, &buf, .cdr_le);
        try enc.write(WriterSample{ .value = value });
        try writer.write(buf.items);
    }

    var value: ReaderSample = undefined;
    var got = false;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and !got) {
        try p1.step(5);
        try p2.step(5);
        got = try reader.take(&value);
    }
    try std.testing.expect(got);
    try std.testing.expectEqual(@as(i16, 5), value.value);
}

test "XTypes primitive widening feeds a dynamic reader" {
    var writer_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer writer_builder.deinit();
    const writer_type = try writer_builder.structType("WidenDynamic", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.int8_type },
    });
    var reader_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer reader_builder.deinit();
    const reader_type = try reader_builder.structType("WidenDynamic", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.int16_type },
    });

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 202,
        .name = "widen-dynamic-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 202,
        .name = "widen-dynamic-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/widen-dynamic", "WidenDynamic", writer_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/widen-dynamic", "WidenDynamic", reader_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matched.items.len > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.local.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.local.matched.items.len);

    const values = [_]ddsz.DynamicValue{.{ .int = -5 }};
    try writer.write(.{ .struct_value = &values });

    var data: ?ddsz.DynamicData = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and data == null) {
        try p1.step(5);
        try p2.step(5);
        data = try reader.take(std.testing.allocator);
    }
    try std.testing.expect(data != null);
    defer data.?.deinit();
    try std.testing.expectEqual(@as(i64, -5), data.?.values[0].int);
}

test "XTypes primitive widening preserves keyed instances" {
    const WriterSample = struct { id: u32, value: i8 };
    const ReaderSample = struct { id: u32, value: i16 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 203,
        .name = "widen-keyed-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 203,
        .name = "widen-keyed-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(WriterSample, &.{"id"}).init(
        &p1,
        "ddsz/widen-keyed",
        "WidenKeyedSample",
        .{ .qos = .{ .reliability = .{ .kind = .best_effort } } },
    );
    defer writer.deinit();
    var reader = try ddsz.TypedReader(ReaderSample).initWithKeyFields(
        &p2,
        "ddsz/widen-keyed",
        "WidenKeyedSample",
        .{ .qos = .{ .reliability = .{ .kind = .best_effort } } },
        &.{"id"},
    );
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const expected_handle = try writer.keyHash(.{ .id = 42, .value = 0 });
    try writer.writeKeyed(.{ .id = 42, .value = -5 });

    var value: ReaderSample = undefined;
    var info: ?ddsz.dds.participant.SampleInfo = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and info == null) {
        try p1.step(5);
        try p2.step(5);
        info = try reader.takeSample(&value);
    }
    try std.testing.expect(info != null);
    try std.testing.expectEqual(@as(u32, 42), value.id);
    try std.testing.expectEqual(@as(i16, -5), value.value);
    try std.testing.expectEqualSlices(u8, &expected_handle, &info.?.instance_handle);

    const keyed = (try reader.getKeyValue(info.?.instance_handle)) orelse return error.MissingKeyValue;
    try std.testing.expectEqual(@as(u32, 42), keyed.id);
    try std.testing.expectEqual(@as(i16, 0), keyed.value);
}

test "XTypes primitive widening feeds a dynamic sequence reader" {
    var writer_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer writer_builder.deinit();
    const writer_values = try writer_builder.sequenceType(&ddsz.dds.dynamic_data.int8_type, 0);
    const writer_type = try writer_builder.structType("WidenSeqDynamic", &.{
        .{ .name = "values", .type = writer_values },
        .{ .name = "tag", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    var reader_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer reader_builder.deinit();
    const reader_values = try reader_builder.sequenceType(&ddsz.dds.dynamic_data.int16_type, 0);
    const reader_type = try reader_builder.structType("WidenSeqDynamic", &.{
        .{ .name = "values", .type = reader_values },
        .{ .name = "tag", .type = &ddsz.dds.dynamic_data.uint64_type },
    });

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 204,
        .name = "widen-seq-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 204,
        .name = "widen-seq-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/widen-seq", "WidenSeqDynamic", writer_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/widen-seq", "WidenSeqDynamic", reader_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matched.items.len > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.local.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.local.matched.items.len);

    const values = [_]ddsz.DynamicValue{ .{ .int = -5 }, .{ .int = 6 }, .{ .int = 7 } };
    const members = [_]ddsz.DynamicValue{
        .{ .sequence = &values },
        .{ .uint = 9 },
    };
    try writer.write(.{ .struct_value = &members });

    var data: ?ddsz.DynamicData = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and data == null) {
        try p1.step(5);
        try p2.step(5);
        data = try reader.take(std.testing.allocator);
    }
    try std.testing.expect(data != null);
    defer data.?.deinit();
    const sequence = data.?.values[0].sequence;
    try std.testing.expectEqual(@as(usize, 3), sequence.len);
    try std.testing.expectEqual(@as(i64, -5), sequence[0].int);
    try std.testing.expectEqual(@as(i64, 6), sequence[1].int);
    try std.testing.expectEqual(@as(i64, 7), sequence[2].int);
    try std.testing.expectEqual(@as(u64, 9), data.?.values[1].uint);
}

test "XTypes primitive widening feeds a dynamic map reader" {
    var writer_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer writer_builder.deinit();
    const writer_map = try writer_builder.mapType(
        &ddsz.dds.dynamic_data.int8_type,
        &ddsz.dds.dynamic_data.int8_type,
        0,
    );
    const writer_type = try writer_builder.structType("WidenMapDynamic", &.{
        .{ .name = "items", .type = writer_map },
    });

    var reader_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer reader_builder.deinit();
    const reader_map = try reader_builder.mapType(
        &ddsz.dds.dynamic_data.int16_type,
        &ddsz.dds.dynamic_data.int16_type,
        0,
    );
    const reader_type = try reader_builder.structType("WidenMapDynamic", &.{
        .{ .name = "items", .type = reader_map },
    });

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 205,
        .name = "widen-map-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 205,
        .name = "widen-map-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/widen-map", "WidenMapDynamic", writer_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/widen-map", "WidenMapDynamic", reader_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matched.items.len > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.local.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.local.matched.items.len);

    const entries = [_]ddsz.DynamicMapEntry{
        .{ .key = .{ .int = -3 }, .value = .{ .int = 11 } },
        .{ .key = .{ .int = 4 }, .value = .{ .int = 12 } },
    };
    const members = [_]ddsz.DynamicValue{.{ .map_value = &entries }};
    try writer.write(.{ .struct_value = &members });

    var data: ?ddsz.DynamicData = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and data == null) {
        try p1.step(5);
        try p2.step(5);
        data = try reader.take(std.testing.allocator);
    }
    try std.testing.expect(data != null);
    defer data.?.deinit();
    const pairs = data.?.values[0].map_value;
    try std.testing.expectEqual(@as(usize, 2), pairs.len);
    try std.testing.expectEqual(@as(i64, -3), pairs[0].key.int);
    try std.testing.expectEqual(@as(i64, 11), pairs[0].value.int);
    try std.testing.expectEqual(@as(i64, 4), pairs[1].key.int);
    try std.testing.expectEqual(@as(i64, 12), pairs[1].value.int);
}

test "dynamic writer and reader expose status and matched data" {
    var builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer builder.deinit();
    const dynamic_type = try builder.structType("DynamicStatusSample", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 206,
        .name = "dynamic-status-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 206,
        .name = "dynamic-status-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dynamic-status", "DynamicStatusSample", dynamic_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/dynamic-status", "DynamicStatusSample", dynamic_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matched.items.len > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.local.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.local.matched.items.len);

    try std.testing.expectEqual(@as(u64, 1), writer.getPublicationMatchedStatus().current_count);
    try std.testing.expectEqual(@as(u64, 1), reader.getSubscriptionMatchedStatus().current_count);
    _ = writer.getOfferedDeadlineMissedStatus();
    _ = writer.getOfferedIncompatibleQosStatus();
    _ = writer.getLivelinessLostStatus();
    _ = writer.getDataWriterCacheStatus();
    _ = reader.getRequestedDeadlineMissedStatus();
    _ = reader.getRequestedIncompatibleQosStatus();
    _ = reader.getLivelinessChangedStatus();
    _ = reader.getSampleRejectedStatus();
    _ = reader.getSampleLostStatus();
    _ = reader.getDataReaderCacheStatus();
    try writer.enable();
    try reader.enable();

    const subscription_guids = try writer.matchedSubscriptionGuids(std.testing.allocator);
    defer std.testing.allocator.free(subscription_guids);
    try std.testing.expectEqual(@as(usize, 1), subscription_guids.len);
    const publication_guids = try reader.matchedPublicationGuids(std.testing.allocator);
    defer std.testing.allocator.free(publication_guids);
    try std.testing.expectEqual(@as(usize, 1), publication_guids.len);

    if (try writer.getMatchedSubscriptionData(std.testing.allocator, subscription_guids[0])) |info| {
        ddsz.Participant.freeEndpointInfo(std.testing.allocator, info);
    } else return error.MissingMatchedSubscription;
    if (try reader.getMatchedPublicationData(std.testing.allocator, publication_guids[0])) |info| {
        ddsz.Participant.freeEndpointInfo(std.testing.allocator, info);
    } else return error.MissingMatchedPublication;

    try std.testing.expect(reader.waitForHistoricalData(0));
    const zero_handle = [_]u8{0} ** 16;
    var handle: [16]u8 = writer.instanceHandle();
    try std.testing.expect(!std.mem.eql(u8, &handle, &zero_handle));
    handle = reader.instanceHandle();
    try std.testing.expect(!std.mem.eql(u8, &handle, &zero_handle));

    const timestamp = types.Timestamp{ .seconds = 1234, .fraction = 0x80000000 };
    const members = [_]ddsz.DynamicValue{.{ .uint = 7 }};
    try writer.writeAt(.{ .struct_value = &members }, timestamp);

    var data: ?ddsz.DynamicData = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and data == null) {
        try p1.step(5);
        try p2.step(5);
        data = try reader.take(std.testing.allocator);
    }
    try std.testing.expect(data != null);
    defer data.?.deinit();
    try std.testing.expectEqual(@as(u64, 7), data.?.values[0].uint);
    try std.testing.expectEqual(timestamp.seconds, data.?.info.timestamp.seconds);
    try std.testing.expectEqual(timestamp.fraction, data.?.info.timestamp.fraction);
}

test "XTypes primitive widening feeds a dynamic nested-struct reader" {
    var writer_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer writer_builder.deinit();
    const writer_inner = try writer_builder.structType("WidenInnerWriter", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.int8_type },
    });
    const writer_type = try writer_builder.structType("WidenNestedOuter", &.{
        .{ .name = "inner", .type = writer_inner },
        .{ .name = "tag", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    var reader_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer reader_builder.deinit();
    const reader_inner = try reader_builder.structType("WidenInnerReader", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.int16_type },
    });
    const reader_type = try reader_builder.structType("WidenNestedOuter", &.{
        .{ .name = "inner", .type = reader_inner },
        .{ .name = "tag", .type = &ddsz.dds.dynamic_data.uint64_type },
    });

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 208,
        .name = "widen-nested-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 208,
        .name = "widen-nested-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/widen-nested", "WidenNestedOuter", writer_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/widen-nested", "WidenNestedOuter", reader_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matched.items.len > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.local.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.local.matched.items.len);

    const inner_members = [_]ddsz.DynamicValue{.{ .int = -5 }};
    const outer_members = [_]ddsz.DynamicValue{
        .{ .struct_value = &inner_members },
        .{ .uint = 9 },
    };
    try writer.write(.{ .struct_value = &outer_members });

    var data: ?ddsz.DynamicData = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and data == null) {
        try p1.step(5);
        try p2.step(5);
        data = try reader.take(std.testing.allocator);
    }
    try std.testing.expect(data != null);
    defer data.?.deinit();
    const inner = data.?.values[0].struct_value;
    try std.testing.expectEqual(@as(usize, 1), inner.len);
    try std.testing.expectEqual(@as(i64, -5), inner[0].int);
    try std.testing.expectEqual(@as(u64, 9), data.?.values[1].uint);
}

test "XTypes primitive widening keeps string members" {
    var writer_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer writer_builder.deinit();
    const writer_type = try writer_builder.structType("WidenStringSample", &.{
        .{ .name = "name", .type = &ddsz.dds.dynamic_data.string_type },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.int8_type },
    });

    var reader_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer reader_builder.deinit();
    const reader_type = try reader_builder.structType("WidenStringSample", &.{
        .{ .name = "name", .type = &ddsz.dds.dynamic_data.string_type },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.int16_type },
    });

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 209,
        .name = "widen-string-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 209,
        .name = "widen-string-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/widen-string", "WidenStringSample", writer_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/widen-string", "WidenStringSample", reader_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matched.items.len > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.local.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.local.matched.items.len);

    const members = [_]ddsz.DynamicValue{
        .{ .string = "hello" },
        .{ .int = -5 },
    };
    try writer.write(.{ .struct_value = &members });

    var data: ?ddsz.DynamicData = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and data == null) {
        try p1.step(5);
        try p2.step(5);
        data = try reader.take(std.testing.allocator);
    }
    try std.testing.expect(data != null);
    defer data.?.deinit();
    try std.testing.expectEqualStrings("hello", data.?.values[0].string);
    try std.testing.expectEqual(@as(i64, -5), data.?.values[1].int);
}

test "XTypes primitive widening keeps identical enum members" {
    const literals = [_]ddsz.dds.dynamic_data.EnumLiteral{
        .{ .name = "red", .value = 0 },
        .{ .name = "green", .value = 1 },
        .{ .name = "blue", .value = 2 },
    };
    var writer_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer writer_builder.deinit();
    const writer_color = try writer_builder.enumType("WidenColor", &literals);
    const writer_type = try writer_builder.structType("WidenEnumOuter", &.{
        .{ .name = "color", .type = writer_color },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.int8_type },
    });

    var reader_builder = ddsz.DynamicTypeBuilder.init(std.testing.allocator);
    defer reader_builder.deinit();
    const reader_color = try reader_builder.enumType("WidenColor", &literals);
    const reader_type = try reader_builder.structType("WidenEnumOuter", &.{
        .{ .name = "color", .type = reader_color },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.int16_type },
    });

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 210,
        .name = "widen-enum-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 210,
        .name = "widen-enum-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/widen-enum", "WidenEnumOuter", writer_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/widen-enum", "WidenEnumOuter", reader_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matched.items.len > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.local.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.local.matched.items.len);

    const members = [_]ddsz.DynamicValue{
        .{ .enum_value = 1 },
        .{ .int = -5 },
    };
    try writer.write(.{ .struct_value = &members });

    var data: ?ddsz.DynamicData = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and data == null) {
        try p1.step(5);
        try p2.step(5);
        data = try reader.take(std.testing.allocator);
    }
    try std.testing.expect(data != null);
    defer data.?.deinit();
    try std.testing.expectEqual(@as(i64, 1), data.?.values[0].enum_value);
    try std.testing.expectEqual(@as(i64, -5), data.?.values[1].int);
}

test "typed wide character samples round trip" {
    const WideSample = struct {
        code: ddsz.cdr.WChar,
        text: ddsz.cdr.WStr,
        seq: u32,
    };
    try std.testing.expect(ddsz.dds.xtypes.supported(WideSample));
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 207,
        .name = "wide-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 207,
        .name = "wide-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(WideSample).init(&p1, "ddsz/wide", "WideSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    // Strict type consistency requires the advertised minimal TypeObject to
    // contain the CHAR16/STRING16 members and match exactly.
    var reader = try ddsz.TypedReader(WideSample).init(&p2, "ddsz/wide", "WideSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = .{ .kind = .disallow_type_coercion },
        },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    const text = [_]u16{ 0x4F60, 0x597D };
    try writer.write(.{ .code = .{ .value = 0x4F60 }, .text = .{ .value = &text }, .seq = 9 });

    var received: ?WideSample = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = try reader.takeAlloc(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer ddsz.cdr.freeDecoded(WideSample, &received.?, std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 0x4F60), received.?.code.value);
    try std.testing.expectEqualSlices(u16, &text, received.?.text.value);
    try std.testing.expectEqual(@as(u32, 9), received.?.seq);
}

test "typed long double samples round trip" {
    const WideFloatSample = struct { value: f128, seq: u32 };
    try std.testing.expect(ddsz.dds.xtypes.supported(WideFloatSample));
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 208,
        .name = "widefloat-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 208,
        .name = "widefloat-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(WideFloatSample).init(&p1, "ddsz/widefloat", "WideFloatSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(WideFloatSample).init(&p2, "ddsz/widefloat", "WideFloatSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = .{ .kind = .disallow_type_coercion },
        },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    try writer.write(.{ .value = 1.5, .seq = 11 });
    var value: WideFloatSample = undefined;
    var got = false;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and !got) {
        try p1.step(5);
        try p2.step(5);
        got = try reader.take(&value);
    }
    try std.testing.expect(got);
    try std.testing.expectEqual(@as(f128, 1.5), value.value);
    try std.testing.expectEqual(@as(u32, 11), value.seq);
}

test "participant message endpoints exchange liveliness" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 106,
        .name = "pmd-1",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 106,
        .name = "pmd-2",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(10);
        try p2.step(10);
        if (p1.participantMessageCounts().rx > 0 and p2.participantMessageCounts().rx > 0) break;
    }
    try std.testing.expect(p1.participantMessageCounts().rx > 0);
    try std.testing.expect(p2.participantMessageCounts().rx > 0);
}

const ListenerCtx = struct {
    count: usize = 0,
};

fn onDataAvailable(context: ?*anyopaque, reader: *ddsz.dds.participant.LocalReader) void {
    _ = reader;
    const ctx: *ListenerCtx = @ptrCast(@alignCast(context.?));
    ctx.count += 1;
}

test "reader listener and blocking wait" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 107,
        .name = "wait-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 107,
        .name = "wait-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/wait", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/wait", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    var listener_ctx = ListenerCtx{};
    reader.setListener(.{ .context = &listener_ctx, .on_data_available = onDataAvailable });

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(writer.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 42);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    try std.testing.expect(reader.waitForData(2000));
    // Listener callbacks run on the participant event thread; wait for the
    // asynchronous dispatch instead of asserting immediately.
    const listener_deadline = types.monotonicNanos() + 500 * std.time.ns_per_ms;
    while (listener_ctx.count == 0 and types.monotonicNanos() < listener_deadline) {
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(listener_ctx.count > 0);
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    std.testing.allocator.free(sample.payload);
    try std.testing.expect(!reader.waitForData(50));
}

test "automatic write coalescing preserves order on a reliable writer" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 112,
        .name = "coalesce-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 112,
        .name = "coalesce-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/coalesce", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 32 },
        },
    });
    const reader = try p2.createReader("ddsz/coalesce", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 32 },
            .resource_limits = .{ .max_samples = 1024, .max_instances = 1, .max_samples_per_instance = 1024 },
        },
    });

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(writer.matched.items.len > 0);

    // A tight burst of single-sample writes exercises the coalescing queue.
    const total: u32 = 32;
    var value: u32 = 0;
    while (value < total) : (value += 1) {
        const payload = try makePayload(std.testing.allocator, value);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }

    var received: u32 = 0;
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and received < total) {
        while (reader.take(std.testing.allocator)) |sample| {
            defer std.testing.allocator.free(sample.payload);
            try std.testing.expectEqual(received, try decodePayload(std.testing.allocator, sample.payload));
            received += 1;
        }
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expectEqual(total, received);
}

test "status condition triggers on matched and deadline statuses" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 113,
        .name = "status-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 113,
        .name = "status-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/status", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            // Offered deadline must be <= the requested deadline.
            .deadline = ddsz.Duration.fromMillis(100),
        },
    });
    const reader = try p2.createReader("ddsz/status", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .deadline = ddsz.Duration.fromMillis(300),
        },
    });

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(writer.matched.items.len > 0);

    const writer_status = writer.readStatus();
    try std.testing.expectEqual(@as(u64, 1), writer_status.publication_matched.current_count);
    try std.testing.expect((writer_status.pending & (1 << @intFromEnum(ddsz.StatusKind.publication_matched))) != 0);

    // Clear the initial subscription/liveliness status before waiting.
    _ = reader.readStatus();

    var status_condition = ddsz.StatusCondition.initReader(reader);
    var wait_set = ddsz.WaitSet.init(std.testing.allocator);
    defer wait_set.deinit();
    try wait_set.add(.{ .status = &status_condition });

    // Deliver one sample so the reader has a receive timestamp; the deadline
    // then expires because no further samples arrive.
    const payload = try makePayload(std.testing.allocator, 5);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    const receive_deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (received == null and types.monotonicNanos() < receive_deadline) {
        received = reader.take(std.testing.allocator);
        if (received == null) ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(received != null);
    std.testing.allocator.free(received.?.payload);

    const triggered = try wait_set.wait(3000);
    try std.testing.expectEqual(@as(usize, 1), triggered.len);
    try std.testing.expect(triggered[0] == .status);

    const reader_status = reader.readStatus();
    try std.testing.expect(reader_status.requested_deadline_missed.total_count >= 1);
    try std.testing.expect((reader_status.pending & (1 << @intFromEnum(ddsz.StatusKind.requested_deadline_missed))) != 0);

    // Reading the status clears the trigger.
    try std.testing.expectEqual(@as(usize, 0), (try wait_set.wait(50)).len);
}

test "sample rejection status counts resource-limit drops" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 114,
        .name = "reject-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 114,
        .name = "reject-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/reject", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/reject", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .resource_limits = .{ .max_samples = 1, .max_instances = 1, .max_samples_per_instance = 1 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    var value: u32 = 0;
    while (value < 3) : (value += 1) {
        const payload = try makePayload(std.testing.allocator, value);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const reader_status = reader.readStatus();
    try std.testing.expect(reader_status.sample_rejected.total_count >= 2);
    try std.testing.expect((reader_status.pending & (1 << @intFromEnum(ddsz.StatusKind.sample_rejected))) != 0);
}

test "read marks samples read and state masks gate ReadCondition" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 115,
        .name = "read-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 115,
        .name = "read-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/read", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/read", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    for ([_]u32{ 10, 20 }) |value| {
        const payload = try makePayload(std.testing.allocator, value);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const any_condition = ddsz.ReadCondition.init(reader);
    try std.testing.expect(any_condition.triggerValue());
    try std.testing.expectEqual(ddsz.SampleStateMask.any, any_condition.getSampleStateMask());
    try std.testing.expectEqual(ddsz.ViewStateMask.any, any_condition.getViewStateMask());
    try std.testing.expectEqual(ddsz.InstanceStateMask.any, any_condition.getInstanceStateMask());

    const not_read_condition = ddsz.ReadCondition.initWithMasks(
        reader,
        ddsz.SampleStateMask.not_read,
        ddsz.ViewStateMask.any,
        ddsz.InstanceStateMask.any,
    );
    try std.testing.expect(not_read_condition.triggerValue());
    try std.testing.expectEqual(ddsz.SampleStateMask.not_read, not_read_condition.getSampleStateMask());

    const first = reader.read(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(first.payload);
    try std.testing.expectEqual(@as(u32, 10), try decodePayload(std.testing.allocator, first.payload));
    const second = reader.read(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(second.payload);
    try std.testing.expectEqual(@as(u32, 20), try decodePayload(std.testing.allocator, second.payload));
    try std.testing.expect(reader.read(std.testing.allocator) == null);

    // All queued samples are now in the READ state.
    try std.testing.expect(!not_read_condition.triggerValue());
    const read_condition = ddsz.ReadCondition.initWithMasks(
        reader,
        ddsz.SampleStateMask.read,
        ddsz.ViewStateMask.any,
        ddsz.InstanceStateMask.any,
    );
    try std.testing.expect(read_condition.triggerValue());
    try std.testing.expectEqual(ddsz.SampleStateMask.read, read_condition.getSampleStateMask());

    // take still returns samples that were previously read.
    const taken_first = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(taken_first.payload);
    try std.testing.expectEqual(@as(u32, 10), try decodePayload(std.testing.allocator, taken_first.payload));
    const taken_second = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(taken_second.payload);
    try std.testing.expectEqual(@as(u32, 20), try decodePayload(std.testing.allocator, taken_second.payload));
    try std.testing.expect(!any_condition.triggerValue());
}

test "content-filtered topic drops non-matching samples" {
    const FilterSample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 116,
        .name = "cft-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 116,
        .name = "cft-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(FilterSample).init(&p1, "ddsz/cft", "FilterSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(FilterSample).initFilteredWithParams(&p2, "ddsz/cft", "FilterSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    }, "value >= %0 AND value < %1", &.{ "10", "20" });
    defer reader.deinit();

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matchedCount() > 0) break;
    }
    try std.testing.expect(reader.local.matchedCount() > 0);

    for ([_]u32{ 5, 15, 25 }) |value| {
        try writer.write(.{ .value = value });
    }
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    // The filter runs before queue insertion, so only value=15 is visible.
    const condition = ddsz.ReadCondition.init(reader.local);
    try std.testing.expect(condition.triggerValue());

    var value: FilterSample = undefined;
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(u32, 15), value.value);
    try std.testing.expect(!(try reader.take(&value)));
    try std.testing.expect(!condition.triggerValue());
}

test "query condition triggers only on matching queued samples" {
    const QuerySample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 117,
        .name = "query-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 117,
        .name = "query-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    var writer = try ddsz.TypedWriter(QuerySample).init(&p1, "ddsz/query", "QuerySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(QuerySample).init(&p2, "ddsz/query", "QuerySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.local.matched.items.len > 0 and reader.local.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(reader.local.matchedCount() > 0);

    var query = try reader.createQueryConditionWithParams("value >= %0", &.{"10"});
    defer query.deinit();
    var wait_set = ddsz.WaitSet.init(std.testing.allocator);
    defer wait_set.deinit();
    try wait_set.add(.{ .query = query.conditionPtr() });

    // A non-matching sample wakes the wait set but does not trigger it.
    try writer.write(.{ .value = 5 });
    try std.testing.expectEqual(@as(usize, 0), (try wait_set.wait(200)).len);

    // A matching sample triggers the condition.
    try writer.write(.{ .value = 15 });
    const triggered = try wait_set.wait(2000);
    try std.testing.expectEqual(@as(usize, 1), triggered.len);
    try std.testing.expect(triggered[0] == .query);

    // The reader itself stays unfiltered, so both samples are queued.
    var value: QuerySample = undefined;
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(u32, 5), value.value);
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(u32, 15), value.value);
    try std.testing.expect(!(try reader.take(&value)));
}

test "query condition exposes and updates expression parameters" {
    const QuerySample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 197,
        .name = "query-param-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 197,
        .name = "query-param-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    var writer = try ddsz.TypedWriter(QuerySample).init(&p1, "ddsz/query-params", "QuerySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(QuerySample).init(&p2, "ddsz/query-params", "QuerySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.local.matched.items.len > 0 and reader.local.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(reader.local.matchedCount() > 0);

    var query = try reader.createQueryConditionWithParams("value >= %0", &.{"10"});
    defer query.deinit();
    try std.testing.expectEqual(ddsz.SampleStateMask.any, query.getSampleStateMask());
    try std.testing.expectEqual(ddsz.ViewStateMask.any, query.getViewStateMask());
    try std.testing.expectEqual(ddsz.InstanceStateMask.any, query.getInstanceStateMask());
    query.setStateMasks(ddsz.SampleStateMask.not_read, ddsz.ViewStateMask.any, ddsz.InstanceStateMask.any);
    try std.testing.expectEqual(ddsz.SampleStateMask.not_read, query.getSampleStateMask());
    query.setStateMasks(ddsz.SampleStateMask.any, ddsz.ViewStateMask.any, ddsz.InstanceStateMask.any);
    try std.testing.expectEqualStrings("value >= %0", query.getQueryExpression());
    try std.testing.expectEqual(@as(usize, 1), query.getQueryParameters().len);
    try std.testing.expectEqualStrings("10", query.getQueryParameters()[0]);

    var wait_set = ddsz.WaitSet.init(std.testing.allocator);
    defer wait_set.deinit();
    try wait_set.add(.{ .query = query.conditionPtr() });

    // Updating the parameters must rebuild the predicate used by the
    // already-registered wait set condition.
    try query.setQueryParameters(&.{"20"});
    try std.testing.expectEqualStrings("20", query.getQueryParameters()[0]);
    try std.testing.expectEqualStrings("value >= %0", query.getQueryExpression());

    try writer.write(.{ .value = 15 });
    try std.testing.expectEqual(@as(usize, 0), (try wait_set.wait(200)).len);
    try writer.write(.{ .value = 25 });
    const triggered = try wait_set.wait(2000);
    try std.testing.expectEqual(@as(usize, 1), triggered.len);

    var value: QuerySample = undefined;
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(u32, 15), value.value);
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(u32, 25), value.value);
}

test "manual-by-topic liveliness requires writer assertions" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 118,
        .name = "topic-liv-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 118,
        .name = "topic-liv-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const liveliness = ddsz.dds.qos.Liveliness{
        .kind = .manual_by_topic,
        .lease_duration = ddsz.Duration.fromMillis(200),
    };
    const writer = try p1.createWriter("ddsz/topic-liv", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .liveliness = liveliness,
        },
    });
    const reader = try p2.createReader("ddsz/topic-liv", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .liveliness = liveliness,
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // Assertions every 50 ms keep the matched writer alive.
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try writer.assertLiveliness();
        try pump(&p1, &p2, types.monotonicNanos() + 50 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
    try std.testing.expectEqual(@as(u64, 0), reader.livelinessChangedCount());

    // Without assertions the lease expires and the writer is removed.
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
    try std.testing.expect(reader.livelinessChangedCount() >= 1);
}

test "incompatible QoS status reports the blocking policy" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 119,
        .name = "iq-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 119,
        .name = "iq-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const rel_writer = try p1.createWriter("ddsz/iq-rel", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const rel_reader = try p2.createReader("ddsz/iq-rel", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    const part_writer = try p1.createWriter("ddsz/iq-part", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "alpha" },
    });
    const part_reader = try p2.createReader("ddsz/iq-part", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "beta" },
    });
    const pres_writer = try p1.createWriter("ddsz/iq-pres", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pres_reader = try p2.createReader("ddsz/iq-pres", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .presentation = .{ .access_scope = .group, .coherent_access = true },
        },
    });

    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    const rel_writer_status = rel_writer.readStatus();
    try std.testing.expectEqual(@as(u64, 1), rel_writer_status.offered_incompatible_qos.total_count);
    try std.testing.expectEqual(ddsz.dds.qos.policy_id.reliability, rel_writer_status.offered_incompatible_qos.last_policy_id);
    try std.testing.expect((rel_writer_status.pending & (1 << @intFromEnum(ddsz.StatusKind.offered_incompatible_qos))) != 0);

    const rel_reader_status = rel_reader.readStatus();
    try std.testing.expectEqual(@as(u64, 1), rel_reader_status.requested_incompatible_qos.total_count);
    try std.testing.expectEqual(ddsz.dds.qos.policy_id.reliability, rel_reader_status.requested_incompatible_qos.last_policy_id);

    const part_writer_status = part_writer.readStatus();
    try std.testing.expectEqual(@as(u64, 1), part_writer_status.offered_incompatible_qos.total_count);
    try std.testing.expectEqual(ddsz.dds.qos.policy_id.partition, part_writer_status.offered_incompatible_qos.last_policy_id);

    const pres_writer_status = pres_writer.readStatus();
    try std.testing.expectEqual(@as(u64, 1), pres_writer_status.offered_incompatible_qos.total_count);
    try std.testing.expectEqual(ddsz.dds.qos.policy_id.presentation, pres_writer_status.offered_incompatible_qos.last_policy_id);
    const pres_reader_status = pres_reader.readStatus();
    try std.testing.expectEqual(ddsz.dds.qos.policy_id.presentation, pres_reader_status.requested_incompatible_qos.last_policy_id);

    // Repeated matching passes must not recount the same remote endpoint.
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 1), part_writer.readStatus().offered_incompatible_qos.total_count);
    try std.testing.expectEqual(@as(u64, 1), part_reader.readStatus().requested_incompatible_qos.total_count);
}

test "wait for acknowledgments tracks reliable readers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 120,
        .name = "ack-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 120,
        .name = "ack-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/ack", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 32 },
        },
    });
    const reader = try p2.createReader("ddsz/ack", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 32 },
            .resource_limits = .{ .max_samples = 1024, .max_instances = 1, .max_samples_per_instance = 1024 },
        },
    });

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(writer.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 1);
    defer std.testing.allocator.free(payload);
    var i: usize = 0;
    while (i < 16) : (i += 1) try writer.write(payload);
    try std.testing.expect(try writer.waitForAcknowledgments(2000));

    // With the reader stopped nothing acknowledges the next sample.
    p2.stop();
    try writer.write(payload);
    try std.testing.expect(!(try writer.waitForAcknowledgments(100)));
}

test "keyed writer computes handles and take_instance selects by instance" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 121,
        .name = "keyed-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 121,
        .name = "keyed-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/keyed", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).init(&p2, "ddsz/keyed", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const sample_a = KeySample{ .id = 1, .value = 11 };
    const sample_b = KeySample{ .id = 2, .value = 22 };
    const handle_a = try writer.keyHash(sample_a);
    const handle_b = try writer.keyHash(sample_b);
    try std.testing.expect(!std.mem.eql(u8, &handle_a, &handle_b));

    try writer.writeKeyed(sample_b);
    try writer.writeKeyed(sample_a);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    // The receiver parsed the same inline key hash.
    const raw = reader.local.readInstance(std.testing.allocator, handle_a) orelse return error.Timeout;
    defer std.testing.allocator.free(raw.payload);
    try std.testing.expect(raw.key_hash != null);
    try std.testing.expectEqualSlices(u8, &handle_a, &raw.key_hash.?);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.alive, reader.local.instanceState(handle_a).?);

    // take_instance selects instance A even though B was written first.
    var value: KeySample = undefined;
    try std.testing.expect(try reader.takeInstance(&value, handle_a));
    try std.testing.expectEqual(@as(u32, 1), value.id);
    try std.testing.expectEqual(@as(u32, 11), value.value);
    try std.testing.expect(!(try reader.takeInstance(&value, handle_a)));

    // The remaining queued sample belongs to instance B.
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(u32, 2), value.id);
    try std.testing.expectEqual(@as(u32, 22), value.value);

    // Dispose and unregister carry the serialized key and update state.
    try writer.dispose(sample_a);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.disposed, reader.local.instanceState(handle_a).?);
    try writer.unregister(sample_b);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.unregistered, reader.local.instanceState(handle_b).?);
}

test "writer data lifecycle autodisposes unregistered instances" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 160,
        .name = "lifecycle-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 160,
        .name = "lifecycle-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/lifecycle", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).init(&p2, "ddsz/lifecycle", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const sample = KeySample{ .id = 7, .value = 70 };
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var value: KeySample = undefined;
    try std.testing.expect(try reader.take(&value));

    try writer.unregister(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const dispose_sample = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(dispose_sample.payload);
    try std.testing.expect(!dispose_sample.valid);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.disposed, dispose_sample.instance_state);

    const unregister_sample = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(unregister_sample.payload);
    try std.testing.expect(!unregister_sample.valid);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.unregistered, unregister_sample.instance_state);
}

test "writer data lifecycle can skip autodispose" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 161,
        .name = "no-autodispose-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 161,
        .name = "no-autodispose-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/no-autodispose", "KeySample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .writer_data_lifecycle = .{ .autodispose_unregistered_instances = false },
        },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).init(&p2, "ddsz/no-autodispose", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const sample = KeySample{ .id = 9, .value = 90 };
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var value: KeySample = undefined;
    try std.testing.expect(try reader.take(&value));

    try writer.unregister(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const unregister_sample = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(unregister_sample.payload);
    try std.testing.expect(!unregister_sample.valid);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.unregistered, unregister_sample.instance_state);
    try std.testing.expect(reader.local.take(std.testing.allocator) == null);
}

test "sample info exposes sample/view state and generation counts" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 164,
        .name = "sampleinfo-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 164,
        .name = "sampleinfo-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/sampleinfo", "KeySample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .writer_data_lifecycle = .{ .autodispose_unregistered_instances = false },
        },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).init(&p2, "ddsz/sampleinfo", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const sample = KeySample{ .id = 5, .value = 50 };
    const handle = try writer.keyHash(sample);
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    // readSample() decodes the payload and reports the pre-read state.
    var value: KeySample = undefined;
    const read_info = (try reader.readSample(&value)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u32, 5), value.id);
    try std.testing.expectEqual(ddsz.SampleState.not_read, read_info.sample_state);
    try std.testing.expectEqual(ddsz.ViewState.new, read_info.view_state);
    try std.testing.expectEqualSlices(u8, &handle, &read_info.instance_handle);
    try std.testing.expectEqual(@as(u32, 0), read_info.disposed_generation_count);
    try std.testing.expectEqual(@as(u32, 0), read_info.no_writers_generation_count);

    // takeSample() after a read reports the sample as already read.
    const taken_info = (try reader.takeSample(&value)) orelse return error.Timeout;
    try std.testing.expectEqual(ddsz.SampleState.read, taken_info.sample_state);
    try std.testing.expectEqual(ddsz.ViewState.new, taken_info.view_state);
    try std.testing.expectEqualSlices(u8, &handle, &taken_info.instance_handle);

    // A second sample of the same live instance is not a new view.
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(try reader.read(&value));
    try std.testing.expectEqual(@as(u32, 5), value.id);
    const second = (try reader.takeSample(&value)) orelse return error.Timeout;
    try std.testing.expectEqual(ddsz.SampleState.read, second.sample_state);
    try std.testing.expectEqual(ddsz.ViewState.not_new, second.view_state);

    // readAlloc() decodes with owned sequences without taking the sample.
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const alloc_value = (try reader.readAlloc(std.testing.allocator)) orelse return error.Timeout;
    defer {
        var tmp = alloc_value;
        ddsz.cdr.freeDecoded(KeySample, &tmp, std.testing.allocator);
    }
    try std.testing.expectEqual(@as(u32, 50), alloc_value.value);
    const after_alloc = (try reader.takeSample(&value)) orelse return error.Timeout;
    try std.testing.expectEqual(ddsz.SampleState.read, after_alloc.sample_state);

    // Disposing the instance increments its disposed generation count. The
    // dispose control sample carries only the key, so take it raw.
    try writer.dispose(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const disposed_sample = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(disposed_sample.payload);
    const disposed = disposed_sample.info();
    try std.testing.expectEqual(ddsz.InstanceState.disposed, disposed.instance_state);
    try std.testing.expect(!disposed.valid);
    try std.testing.expectEqual(@as(u32, 1), disposed.disposed_generation_count);
    try std.testing.expectEqual(@as(u32, 0), disposed.no_writers_generation_count);

    // The disposed instance was dropped once its last sample was taken, so
    // re-writing the key starts a brand-new instance with reset counters.
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const revived = (try reader.takeSample(&value)) orelse return error.Timeout;
    try std.testing.expectEqual(ddsz.InstanceState.alive, revived.instance_state);
    try std.testing.expectEqual(ddsz.ViewState.new, revived.view_state);
    try std.testing.expectEqual(@as(u32, 0), revived.disposed_generation_count);

    // Unregistering (without autodispose) increments the no-writers count.
    try writer.unregister(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const unregistered_sample = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(unregistered_sample.payload);
    const unregistered = unregistered_sample.info();
    try std.testing.expectEqual(ddsz.InstanceState.unregistered, unregistered.instance_state);
    try std.testing.expectEqual(@as(u32, 1), unregistered.no_writers_generation_count);
}

test "keyed writer lookup_instance and get_key_value" {
    const KeySample = struct { id: u32, value: u32 };

    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 165,
        .name = "key-value-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p, "ddsz/keyvalue", "KeySample", .{});
    defer writer.deinit();

    const sample = KeySample{ .id = 42, .value = 420 };
    const handle = try writer.lookupInstance(sample);
    const expected = try writer.keyHash(sample);
    try std.testing.expectEqualSlices(u8, &expected, &handle);
    try std.testing.expectEqualSlices(u8, &handle, &(try writer.registerInstance(sample)));

    const key_value = (try writer.getKeyValue(handle)) orelse return error.MissingKey;
    try std.testing.expectEqual(@as(u32, 42), key_value.id);
    try std.testing.expectEqual(@as(u32, 0), key_value.value);

    // Handles this writer has not produced are unknown.
    const unknown = [_]u8{0xaa} ** 16;
    try std.testing.expect((try writer.getKeyValue(unknown)) == null);

    // Writing, disposing and unregistering also register the key.
    try writer.writeKeyed(sample);
    try std.testing.expect((try writer.getKeyValue(handle)) != null);
    try writer.dispose(sample);
    try writer.unregister(sample);
    const after = (try writer.getKeyValue(handle)) orelse return error.MissingKey;
    try std.testing.expectEqual(@as(u32, 42), after.id);
}

test "keyed reader lookup_instance and get_key_value" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 166,
        .name = "keyvalue-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 166,
        .name = "keyvalue-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/keyvalue2", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).initWithKeyFields(&p2, "ddsz/keyvalue2", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    }, &.{"id"});
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const sample = KeySample{ .id = 77, .value = 770 };
    const handle = try writer.keyHash(sample);
    try std.testing.expectEqualSlices(u8, &handle, &(try reader.lookupInstance(sample)));

    // Nothing is cached before a sample arrives.
    try std.testing.expect((try reader.getKeyValue(handle)) == null);

    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const cached = (try reader.getKeyValue(handle)) orelse return error.MissingKey;
    try std.testing.expectEqual(@as(u32, 77), cached.id);
    try std.testing.expectEqual(@as(u32, 0), cached.value);

    // The key stays available after the sample is taken.
    var value: KeySample = undefined;
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(u32, 770), value.value);
    const after_take = (try reader.getKeyValue(handle)) orelse return error.MissingKey;
    try std.testing.expectEqual(@as(u32, 77), after_take.id);

    const unknown = [_]u8{0xbb} ** 16;
    try std.testing.expect((try reader.getKeyValue(unknown)) == null);
}

test "plain keyed writes derive instance handles on keyed readers" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 172,
        .name = "derive-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 172,
        .name = "derive-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/derive", "DeriveSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).initWithKeyFields(&p2, "ddsz/derive", "DeriveSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    }, &.{"id"});
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    // Plain write(): no inline KeyHash, the reader derives the instance from
    // the payload using its key fields.
    try writer.write(.{ .id = 7, .value = 70 });
    try writer.write(.{ .id = 8, .value = 80 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const h7 = try writer.keyHash(.{ .id = 7, .value = 0 });
    const h8 = try writer.keyHash(.{ .id = 8, .value = 0 });
    try std.testing.expectEqual(ddsz.InstanceState.alive, reader.local.instanceState(h7).?);
    try std.testing.expectEqual(ddsz.InstanceState.alive, reader.local.instanceState(h8).?);

    const key_value = (try reader.getKeyValue(h7)) orelse return error.MissingKey;
    try std.testing.expectEqual(@as(u32, 7), key_value.id);

    var value: KeySample = undefined;
    try std.testing.expect(try reader.takeInstance(&value, h7));
    try std.testing.expectEqual(@as(u32, 7), value.id);
    const info = (try reader.takeSample(&value)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u32, 8), value.id);
    try std.testing.expectEqualSlices(u8, &h8, &info.instance_handle);
}

test "dead instances are removed after their samples are taken" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 176,
        .name = "drop-instance-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 176,
        .name = "drop-instance-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/drop-instance", "DropSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).initWithKeyFields(&p2, "ddsz/drop-instance", "DropSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    }, &.{"id"});
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const sample = KeySample{ .id = 1, .value = 10 };
    const handle = try writer.keyHash(sample);
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var value: KeySample = undefined;
    try std.testing.expect(try reader.take(&value));
    // An alive instance stays registered even with no queued samples.
    try std.testing.expectEqual(ddsz.InstanceState.alive, reader.local.instanceState(handle).?);
    try std.testing.expect((try reader.getKeyValue(handle)) != null);

    // Unregister (autodispose sends dispose + unregister); once the control
    // samples are drained the dead instance is removed.
    try writer.unregister(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    while (reader.local.take(std.testing.allocator)) |control| std.testing.allocator.free(control.payload);
    try std.testing.expect(reader.local.instanceState(handle) == null);
    try std.testing.expect((try reader.getKeyValue(handle)) == null);

    // A new sample starts a fresh instance with a new view and reset counters.
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const info = (try reader.takeSample(&value)) orelse return error.Timeout;
    try std.testing.expectEqual(ddsz.ViewState.new, info.view_state);
    try std.testing.expectEqual(@as(u32, 0), info.disposed_generation_count);
    try std.testing.expectEqual(ddsz.InstanceState.alive, reader.local.instanceState(handle).?);
}

test "write params carry related sample identity and source timestamp" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 177,
        .name = "write-params-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 177,
        .name = "write-params-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/write-params", "WriteParamsSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).initWithKeyFields(&p2, "ddsz/write-params", "WriteParamsSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    }, &.{"id"});
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const request = ddsz.SampleIdentity{
        .writer_guid = writer.local().guid,
        .sequence_number = ddsz.SequenceNumber.fromI64(42),
    };
    const timestamp = ddsz.Time{ .seconds = 1_700_000_000, .fraction = 0x8000_0000 };
    try writer.writeKeyedWithParams(.{ .id = 7, .value = 11 }, .{
        .source_timestamp = timestamp,
        .related_sample_identity = request,
    });

    var value: KeySample = undefined;
    var info: ?ddsz.SampleInfo = null;
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and info == null) {
        try p1.step(5);
        try p2.step(5);
        info = try reader.takeSample(&value);
    }
    const first = info orelse return error.Timeout;
    try std.testing.expectEqual(@as(u32, 7), value.id);
    try std.testing.expectEqual(@as(u32, 11), value.value);
    try std.testing.expect(first.related_sample_identity.eql(request));
    try std.testing.expect(first.sample_identity.writer_guid.eql(writer.local().guid));
    try std.testing.expectEqual(@as(i64, 1), first.sample_identity.sequence_number.toI64());
    try std.testing.expectEqual(timestamp.seconds, first.timestamp.seconds);
    try std.testing.expectEqual(timestamp.fraction, first.timestamp.fraction);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    // A plain write carries no related identity.
    try writer.write(.{ .id = 7, .value = 12 });
    var second_info: ?ddsz.SampleInfo = null;
    const second_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < second_deadline and second_info == null) {
        try p1.step(5);
        try p2.step(5);
        second_info = try reader.takeSample(&value);
    }
    const second = second_info orelse return error.Timeout;
    try std.testing.expectEqual(@as(u32, 12), value.value);
    try std.testing.expect(second.related_sample_identity.isUnknown());
    try std.testing.expectEqual(@as(i64, 2), second.sample_identity.sequence_number.toI64());
}

test "readers can disable positive acknowledgments" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 178,
        .name = "positive-acks-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 178,
        .name = "positive-acks-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/positive-acks", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            // Depth one makes an unacknowledged reader visible as writer
            // backpressure, which this QoS must not cause.
            .history = .{ .kind = .keep_last, .depth = 1 },
            .disable_positive_acks = true,
        },
    });
    const reader = try p2.createReader("ddsz/positive-acks", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .disable_positive_acks = true,
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    try writer.write("one!");
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const first = reader.take(std.testing.allocator) orelse return error.MissingSample;
    defer std.testing.allocator.free(first.payload);
    try std.testing.expectEqualStrings("one!", first.payload);
    // The reader never acknowledged the sample.
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);
    try std.testing.expectEqual(@as(i64, 0), writer.matched.items[0].acked_through);

    // A depth-one history must not block on a reader that never acks.
    try writer.write("two!");
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const second = reader.take(std.testing.allocator) orelse return error.MissingSample;
    defer std.testing.allocator.free(second.payload);
    try std.testing.expectEqualStrings("two!", second.payload);
    try std.testing.expectEqual(@as(i64, 0), writer.matched.items[0].acked_through);
    try std.testing.expect(try writer.waitForAcknowledgments(100));

    // Discovery exposes the remote reader's policy.
    const infos = try p1.snapshotEndpoints(std.testing.allocator);
    defer {
        for (infos) |info| ddsz.Participant.freeEndpointInfo(std.testing.allocator, info);
        std.testing.allocator.free(infos);
    }
    var found = false;
    for (infos) |info| {
        if (info.guid.eql(reader.guid)) {
            found = true;
            try std.testing.expect(info.disable_positive_acks);
        }
    }
    try std.testing.expect(found);
}

test "reader key APIs require key fields" {
    const KeySample = struct { id: u32, value: u32 };

    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 167,
        .name = "plain-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();

    var reader = try ddsz.TypedReader(KeySample).init(&p, "ddsz/keyvalue3", "KeySample", .{
        .with_key = true,
    });
    defer reader.deinit();

    const sample = KeySample{ .id = 1, .value = 2 };
    try std.testing.expectError(error.KeyFieldsNotConfigured, reader.lookupInstance(sample));
    try std.testing.expectError(error.KeyFieldsNotConfigured, reader.getKeyValue([_]u8{0} ** 16));
}

test "read_w_condition and take_w_condition filter by expression" {
    const Sample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 168,
        .name = "condition-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 168,
        .name = "condition-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(Sample).init(&p1, "ddsz/conditions", "CondSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(Sample).init(&p2, "ddsz/conditions", "CondSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    try writer.write(.{ .id = 1, .value = 5 });
    try writer.write(.{ .id = 2, .value = 15 });
    try writer.write(.{ .id = 3, .value = 25 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    var query = try reader.createQueryConditionWithParams("value >= %0", &.{"10"});
    defer query.deinit();

    // readWithCondition does not remove the sample; the default masks include
    // already-read samples.
    var value: Sample = undefined;
    try std.testing.expect(try reader.readWithCondition(&value, &query));
    try std.testing.expectEqual(@as(u32, 2), value.id);
    try std.testing.expect(try reader.readWithCondition(&value, &query));
    try std.testing.expectEqual(@as(u32, 2), value.id);

    // takeWithCondition removes matching samples and skips non-matching ones.
    try std.testing.expect(try reader.takeWithCondition(&value, &query));
    try std.testing.expectEqual(@as(u32, 2), value.id);
    try std.testing.expect(try reader.takeWithCondition(&value, &query));
    try std.testing.expectEqual(@as(u32, 3), value.id);
    try std.testing.expect(!(try reader.takeWithCondition(&value, &query)));

    // The filtered-out sample is still queued.
    try std.testing.expect(try reader.takeNextSample(&value));
    try std.testing.expectEqual(@as(u32, 1), value.id);

    // Plain ReadCondition state masks gate eligibility.
    try writer.write(.{ .id = 4, .value = 40 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var any_condition = reader.createReadCondition(
        ddsz.SampleStateMask.any,
        ddsz.ViewStateMask.any,
        ddsz.InstanceStateMask.any,
    );
    var unread_condition = reader.createReadCondition(
        ddsz.SampleStateMask.not_read,
        ddsz.ViewStateMask.any,
        ddsz.InstanceStateMask.any,
    );
    try std.testing.expect(try reader.readWithReadCondition(&value, &any_condition));
    try std.testing.expectEqual(@as(u32, 4), value.id);
    try std.testing.expect(!(try reader.readWithReadCondition(&value, &unread_condition)));
    try std.testing.expect(try reader.takeWithReadCondition(&value, &any_condition));
    try std.testing.expectEqual(@as(u32, 4), value.id);
    try std.testing.expect(try reader.readNextSample(&value) == false);
}

test "matched endpoint introspection" {
    const Sample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 169,
        .name = "matched-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 169,
        .name = "matched-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(Sample).init(&p1, "ddsz/matched", "MatchedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(Sample).init(&p2, "ddsz/matched", "MatchedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    const publications = try reader.matchedPublicationGuids(std.testing.allocator);
    defer std.testing.allocator.free(publications);
    try std.testing.expectEqual(@as(usize, 1), publications.len);
    try std.testing.expect(publications[0].eql(writer.local.guid));
    try std.testing.expectEqualSlices(u8, &writer.local.guid.toBytes(), &reader.local.readStatus().subscription_matched.last_handle);
    try std.testing.expectEqualSlices(u8, &writer.local.guid.toBytes(), &writer.local.instanceHandle());
    try std.testing.expectEqualSlices(u8, &reader.local.guid.toBytes(), &reader.local.instanceHandle());

    const publication = (try reader.getMatchedPublicationData(std.testing.allocator, publications[0])) orelse
        return error.MissingEndpoint;
    defer ddsz.Participant.freeEndpointInfo(std.testing.allocator, publication);
    try std.testing.expectEqual(ddsz.discovery.sedp.EndpointKind.writer, publication.kind);
    try std.testing.expectEqualStrings("ddsz/matched", publication.topic_name);
    try std.testing.expectEqualStrings("MatchedSample", publication.type_name);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.best_effort, publication.reliability);

    const subscriptions = try writer.matchedSubscriptionGuids(std.testing.allocator);
    defer std.testing.allocator.free(subscriptions);
    try std.testing.expectEqual(@as(usize, 1), subscriptions.len);
    try std.testing.expect(subscriptions[0].eql(reader.local.guid));
    try std.testing.expectEqualSlices(u8, &reader.local.guid.toBytes(), &writer.local.readStatus().publication_matched.last_handle);

    const subscription = (try writer.getMatchedSubscriptionData(std.testing.allocator, subscriptions[0])) orelse
        return error.MissingEndpoint;
    defer ddsz.Participant.freeEndpointInfo(std.testing.allocator, subscription);
    try std.testing.expectEqual(ddsz.discovery.sedp.EndpointKind.reader, subscription.kind);
    try std.testing.expectEqualStrings("ddsz/matched", subscription.topic_name);

    try std.testing.expect((try reader.getMatchedPublicationData(std.testing.allocator, ddsz.rtps.types.Guid.unknown)) == null);

    const topics = try p2.discoveredTopics(std.testing.allocator);
    defer ddsz.Participant.freeDiscoveredTopics(std.testing.allocator, topics);
    try std.testing.expectEqual(@as(usize, 1), topics.len);
    try std.testing.expectEqualStrings("ddsz/matched", topics[0].name);
    try std.testing.expectEqualStrings("MatchedSample", topics[0].type_name);
    try std.testing.expectEqual(@as(usize, 1), topics[0].writer_count);
    try std.testing.expectEqual(@as(usize, 0), topics[0].reader_count);

    const found = (try p1.findTopic(std.testing.allocator, "ddsz/matched")) orelse return error.MissingTopic;
    defer {
        std.testing.allocator.free(found.name);
        std.testing.allocator.free(found.type_name);
    }
    try std.testing.expectEqualStrings("MatchedSample", found.type_name);
    try std.testing.expectEqual(@as(usize, 0), found.writer_count);
    try std.testing.expectEqual(@as(usize, 1), found.reader_count);

    // A discovered writer on a different topic is not in the match set, so
    // its data is not returned by get_matched_publication_data.
    const other_writer = try p1.createWriter("ddsz/matched-other", "MatchedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(other_writer);
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);
    const other_info = (try p2.endpointInfo(std.testing.allocator, other_writer.guid)) orelse
        return error.MissingEndpoint;
    ddsz.Participant.freeEndpointInfo(std.testing.allocator, other_info);
    try std.testing.expect((try reader.getMatchedPublicationData(std.testing.allocator, other_writer.guid)) == null);
}

test "write_w_timestamp carries an explicit source timestamp" {
    const Sample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 171,
        .name = "timestamp-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 171,
        .name = "timestamp-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(Sample).init(&p1, "ddsz/timestamp", "TimestampSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(Sample).init(&p2, "ddsz/timestamp", "TimestampSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    const explicit = ddsz.rtps.types.Timestamp{ .seconds = 1234, .fraction = 0x8000_0000 };
    try writer.writeAt(.{ .id = 1, .value = 10 }, explicit);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const first = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(first.payload);
    try std.testing.expectEqual(@as(i32, 1234), first.timestamp.seconds);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), first.timestamp.fraction);

    // The override is restored, so a plain write uses the wall clock.
    try std.testing.expect(writer.local.sourceTimestamp() == null);
    try writer.write(.{ .id = 2, .value = 20 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const second = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(second.payload);
    try std.testing.expect(second.timestamp.seconds > 1_700_000_000);

    var keyed_writer = try ddsz.KeyedWriter(Sample, &.{"id"}).init(&p1, "ddsz/timestamp-keyed", "TimestampSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer keyed_writer.deinit();
    var keyed_reader = try ddsz.TypedReader(Sample).init(&p2, "ddsz/timestamp-keyed", "TimestampSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    defer keyed_reader.deinit();
    try pumpUntilMatched(keyed_writer.local(), keyed_reader.local, &p1, &p2, 3000);

    try keyed_writer.writeKeyedAt(.{ .id = 3, .value = 30 }, explicit);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const keyed = keyed_reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(keyed.payload);
    try std.testing.expectEqual(@as(i32, 1234), keyed.timestamp.seconds);

    // dispose_w_timestamp carries the explicit timestamp on the control sample.
    try keyed_writer.disposeAt(.{ .id = 3, .value = 30 }, explicit);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const disposed = keyed_reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(disposed.payload);
    try std.testing.expect(!disposed.valid);
    try std.testing.expectEqual(@as(i32, 1234), disposed.timestamp.seconds);
    try std.testing.expect(keyed_writer.local().sourceTimestamp() == null);
}

test "keyed filtered reader combines key derivation and filtering" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 175,
        .name = "keyed-filter-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 175,
        .name = "keyed-filter-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/keyed-filter", "KeyedFilterSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).initFilteredWithKeyFields(
        &p2,
        "ddsz/keyed-filter",
        "KeyedFilterSample",
        .{ .qos = .{ .reliability = .{ .kind = .best_effort } } },
        "value >= 50",
        &.{"id"},
    );
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    try writer.write(.{ .id = 1, .value = 10 });
    try writer.write(.{ .id = 2, .value = 60 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const h1 = try writer.keyHash(.{ .id = 1, .value = 0 });
    const h2 = try writer.keyHash(.{ .id = 2, .value = 0 });
    // The filtered-out sample leaves no instance or cached key behind.
    try std.testing.expect(reader.local.instanceState(h1) == null);
    try std.testing.expect((try reader.getKeyValue(h1)) == null);

    var value: KeySample = undefined;
    const info = (try reader.takeSample(&value)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u32, 2), value.id);
    try std.testing.expectEqualSlices(u8, &h2, &info.instance_handle);
    try std.testing.expect(!(try reader.take(&value)));
}

test "delete_contained_entities removes local endpoints" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 174,
        .name = "delete-entities",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();

    const writer_a = try p1.createWriter("ddsz/delete-a", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const writer_b = try p1.createWriter("ddsz/delete-b", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p1.createReader("ddsz/delete-c", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    _ = writer_a;
    _ = writer_b;
    _ = reader;
    try std.testing.expectEqual(@as(usize, 2), p1.writers.items.len);
    try std.testing.expectEqual(@as(usize, 1), p1.readers.items.len);

    p1.deleteContainedEntities();
    try std.testing.expectEqual(@as(usize, 0), p1.writers.items.len);
    try std.testing.expectEqual(@as(usize, 0), p1.readers.items.len);

    // The participant stays usable after deleting its contained entities.
    const after = try p1.createWriter("ddsz/delete-after", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    p1.destroyWriter(after);
}

test "ignore_participant and ignore_writer drop remote state" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 162,
        .name = "ignore-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 162,
        .name = "ignore-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/ignore", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/ignore", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 1);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const first = reader.take(std.testing.allocator) orelse return error.Timeout;
    std.testing.allocator.free(first.payload);

    try p2.ignoreWriter(writer.guid);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), reader.matched.items.len);

    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(reader.take(std.testing.allocator) == null);

    try p2.ignoreParticipant(p1.guid_prefix);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), p2.participantCount());
}

test "ignore_topic drops remote endpoints and future announcements" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 228,
        .name = "ignore-topic-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 228,
        .name = "ignore-topic-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer_a = try p1.createWriter("ddsz/ignore-topic-a", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const writer_b = try p1.createWriter("ddsz/ignore-topic-b", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader_a = try p2.createReader("ddsz/ignore-topic-a", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader_b = try p2.createReader("ddsz/ignore-topic-b", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer_a, reader_a, &p1, &p2, 3000);
    try pumpUntilMatched(writer_b, reader_b, &p1, &p2, 3000);

    // Lookups and status snapshots match the DDS operations.
    try std.testing.expect(p1.lookupWriter("ddsz/ignore-topic-b", "TestSample") == writer_b);
    try std.testing.expect(p2.lookupReader("ddsz/ignore-topic-b", "TestSample") == reader_b);
    try std.testing.expect(p1.lookupWriter("ddsz/missing", "TestSample") == null);
    try std.testing.expect(p1.getCurrentTime().seconds > 0);
    const matched_bit = @as(u32, 1) << @intFromEnum(ddsz.StatusKind.subscription_matched);
    try std.testing.expect((reader_b.statusChanges() & matched_bit) != 0);
    _ = reader_b.readStatus();
    try std.testing.expectEqual(@as(u32, 0), reader_b.statusChanges());

    try p2.ignoreTopic("ddsz/ignore-topic-a");
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), reader_a.matched.items.len);
    try std.testing.expect((try p2.endpointInfo(std.testing.allocator, writer_a.guid)) == null);

    const payload_a = try makePayload(std.testing.allocator, 0xaa);
    defer std.testing.allocator.free(payload_a);
    const payload_b = try makePayload(std.testing.allocator, 0xbb);
    defer std.testing.allocator.free(payload_b);
    try writer_a.write(payload_a);
    try writer_b.write(payload_b);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(reader_a.take(std.testing.allocator) == null);
    const received = reader_b.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(received.payload);
    try std.testing.expectEqual(@as(u32, 0xbb), try decodePayload(std.testing.allocator, received.payload));

    // A writer created on the ignored topic after the call is not discovered.
    const writer_c = try p1.createWriter("ddsz/ignore-topic-a", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect((try p2.endpointInfo(std.testing.allocator, writer_c.guid)) == null);
}

test "property QoS is advertised and discovered" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .name = "property-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .properties = .{
            .properties = &.{.{ .name = "ddsz.participant", .value = "p1" }},
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .name = "property-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var participant_properties = (try p2.copyParticipantProperties(std.testing.allocator, p1.guid_prefix)) orelse
        return error.MissingProperties;
    defer participant_properties.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("p1", participant_properties.find("ddsz.participant").?);

    const writer = try p1.createWriter("ddsz/properties", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .transport_priority = 5,
            .properties = .{
                .properties = &.{.{ .name = "ddsz.endpoint", .value = "alpha" }},
                .binary_properties = &.{.{ .name = "blob", .value = &.{ 9, 8, 7 } }},
            },
        },
    });
    const reader = try p2.createReader("ddsz/properties", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const infos = try p2.snapshotEndpoints(std.testing.allocator);
    defer {
        for (infos) |info| ddsz.Participant.freeEndpointInfo(std.testing.allocator, info);
        std.testing.allocator.free(infos);
    }
    var found = false;
    for (infos) |info| {
        if (!info.guid.eql(writer.guid)) continue;
        found = true;
        try std.testing.expectEqual(@as(i32, 5), info.transport_priority);
        try std.testing.expectEqualStrings("alpha", info.properties.find("ddsz.endpoint").?);
        try std.testing.expectEqual(@as(usize, 1), info.properties.binary_count);
        try std.testing.expectEqualSlices(u8, &.{ 9, 8, 7 }, info.properties.binary_properties[0].value);
    }
    try std.testing.expect(found);
}

test "EntityFactory autoenable defers discovery and matching" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 231,
        .name = "entity-factory-writer",
        .autoenable_created_entities = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 231,
        .name = "entity-factory-reader",
        .autoenable_created_entities = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/entity-factory", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/entity-factory", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try std.testing.expect(!writer.isEnabled());
    try std.testing.expect(!reader.isEnabled());
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 0), reader.matched.items.len);
    try std.testing.expect((try p2.endpointInfo(std.testing.allocator, writer.guid)) == null);

    const payload = try makePayload(std.testing.allocator, 0xef);
    defer std.testing.allocator.free(payload);
    try std.testing.expectError(error.NotEnabled, writer.write(payload));
    try std.testing.expect(reader.take(std.testing.allocator) == null);

    try writer.enable();
    try reader.enable();
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const received = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(received.payload);
    try std.testing.expectEqual(@as(u32, 0xef), try decodePayload(std.testing.allocator, received.payload));
}

test "takeLoan borrows payloads until returnLoan" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 231,
        .name = "loan-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 231,
        .name = "loan-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/loan", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/loan", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    var seq: u32 = 0;
    while (seq < 3) : (seq += 1) {
        const payload = try makePayload(std.testing.allocator, seq);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    var loan = try reader.takeLoan(std.testing.allocator, 10);
    defer loan.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), loan.samples.len);
    for (loan.samples, 0..) |sample, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i)), try decodePayload(std.testing.allocator, sample.payload));
    }

    // Receives after the loan use a fresh arena; borrowed bytes stay valid.
    const fourth = try makePayload(std.testing.allocator, 3);
    defer std.testing.allocator.free(fourth);
    try writer.write(fourth);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const taken = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(taken.payload);
    try std.testing.expectEqual(@as(u32, 3), try decodePayload(std.testing.allocator, taken.payload));
    try std.testing.expectEqual(@as(u32, 0), try decodePayload(std.testing.allocator, loan.samples[0].payload));

    // A partial loan leaves the remaining samples available to normal takes.
    var more: u32 = 10;
    while (more < 13) : (more += 1) {
        const payload = try makePayload(std.testing.allocator, more);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var partial = try reader.takeLoan(std.testing.allocator, 1);
    defer partial.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), partial.samples.len);
    try std.testing.expectEqual(@as(u32, 10), try decodePayload(std.testing.allocator, partial.samples[0].payload));
    var remaining: usize = 0;
    while (reader.take(std.testing.allocator)) |sample| {
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqual(@as(u32, @intCast(11 + remaining)), try decodePayload(std.testing.allocator, sample.payload));
        remaining += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), remaining);
}

test "DDS-RPC request and reply correlate by request id" {
    const Req = struct { value: u32 };
    const Rep = struct { doubled: u32 };
    const Handler = struct {
        fn handle(_: ?*anyopaque, request: *const Req) Rep {
            return .{ .doubled = request.value * 2 };
        }
    };

    var client = try ddsz.Participant.init(std.heap.smp_allocator, .{
        .domain_id = 231,
        .name = "rpc-client",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer client.deinit();
    var server = try ddsz.Participant.init(std.heap.smp_allocator, .{
        .domain_id = 231,
        .name = "rpc-server",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server.deinit();
    try pumpUntilDiscovered(&client, &server, 3000);

    const ReplierType = ddsz.rpc.Replier(Req, Rep);
    var replier = try ReplierType.init(&server, "calc", null, Handler.handle, .{});
    defer replier.deinit();
    var requester = try ddsz.rpc.Requester(Req, Rep).init(&client, "calc", .{});
    defer requester.deinit();

    const ServerCtx = struct {
        replier: *ReplierType,
        stop: *std.atomic.Value(bool),
        fn run(ctx: *@This()) void {
            while (!ctx.stop.load(.acquire)) {
                _ = ctx.replier.serve(10) catch break;
            }
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    var ctx = ServerCtx{ .replier = &replier, .stop = &stop };
    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{&ctx});
    defer {
        stop.store(true, .release);
        thread.join();
    }

    var i: u32 = 1;
    while (i <= 3) : (i += 1) {
        var reply = try requester.call(.{ .value = i }, 5000);
        defer reply.deinit(std.heap.smp_allocator);
        try std.testing.expectEqual(ddsz.rpc.RemoteException.ok, reply.header.remote_ex);
        try std.testing.expectEqual(i * 2, reply.body.doubled);
    }
}

test "Topic entities bind writers and readers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "topic-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "topic-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const topic_qos = ddsz.TopicQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_last, .depth = 8 },
        .transport_priority = 3,
        .topic_data = "meta",
    };
    const topic_w = try p1.createTopic("ddsz/topic-entity", "TestSample", topic_qos);
    const topic_r = try p2.createTopic("ddsz/topic-entity", "TestSample", topic_qos);
    try std.testing.expect(p1.lookupTopic("ddsz/topic-entity") == topic_w);
    try std.testing.expectEqualStrings("meta", topic_w.qos.topic_data);
    try std.testing.expectEqualStrings("ddsz/topic-entity", topic_w.getName());
    try std.testing.expectEqualStrings("TestSample", topic_w.getTypeName());
    try std.testing.expectEqualStrings("meta", topic_w.getQos().topic_data);
    try std.testing.expect(topic_w.getParticipant() == &p1);
    try std.testing.expectError(
        error.TopicTypeMismatch,
        p1.createTopic("ddsz/topic-entity", "OtherType", .{}),
    );
    const same = try p1.createTopic("ddsz/topic-entity", "TestSample", topic_qos);
    try std.testing.expect(same == topic_w);

    var writer_qos = ddsz.dds.qos.WriterQos{};
    ddsz.dds.topic.copyToWriterQos(&writer_qos, topic_qos);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, writer_qos.reliability.kind);
    try std.testing.expectEqual(@as(i32, 8), writer_qos.history.depth);
    try std.testing.expectEqual(@as(i32, 3), writer_qos.transport_priority);
    try std.testing.expectEqualStrings("meta", writer_qos.topic_data);
    var reader_qos = ddsz.dds.qos.ReaderQos{};
    ddsz.dds.topic.copyToReaderQos(&reader_qos, topic_qos);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, reader_qos.reliability.kind);
    try std.testing.expectEqualStrings("meta", reader_qos.topic_data);

    const writer = try p1.createWriterOnTopic(topic_w, .{});
    const reader = try p2.createReaderOnTopic(topic_r, .{});
    try std.testing.expect(writer.topic_ref == topic_w);
    try std.testing.expect(reader.topic_ref == topic_r);
    try std.testing.expect(writer.getTopic() == topic_w);
    try std.testing.expect(reader.getTopicDescription().?.topic == topic_r);
    try std.testing.expectError(error.TopicInUse, p1.deleteTopic(topic_w));
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0x70c);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const received = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(received.payload);
    try std.testing.expectEqual(@as(u32, 0x70c), try decodePayload(std.testing.allocator, received.payload));

    p2.destroyReader(reader);
    try p2.deleteTopic(topic_r);
    try std.testing.expect(p2.lookupTopic("ddsz/topic-entity") == null);

    p1.destroyWriter(writer);
    try p1.deleteTopic(topic_w);
    try std.testing.expect(p1.lookupTopic("ddsz/topic-entity") == topic_w);
    try p1.deleteTopic(same);
    try std.testing.expect(p1.lookupTopic("ddsz/topic-entity") == null);
}

test "Publisher and Subscriber entities apply partition QoS" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .name = "pubsub-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .name = "pubsub-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const publisher = try p1.createPublisher(.{
        .partition = "alpha",
        .autoenable_created_entities = false,
    });
    const subscriber_alpha = try p2.createSubscriber(.{ .partition = "alpha" });
    const subscriber_beta = try p2.createSubscriber(.{ .partition = "beta" });

    const writer = try publisher.createDataWriter("ddsz/pubsub", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader_alpha = try subscriber_alpha.createDataReader("ddsz/pubsub", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader_beta = try subscriber_beta.createDataReader("ddsz/pubsub", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try std.testing.expect(!writer.isEnabled());
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 0), reader_alpha.matched.items.len);

    try std.testing.expect(publisher.lookupDataWriter("ddsz/pubsub") == writer);
    try std.testing.expect(subscriber_alpha.lookupDataReader("ddsz/pubsub") == reader_alpha);
    try std.testing.expect(publisher.getParticipant() == &p1);
    try std.testing.expect(subscriber_alpha.getParticipant() == &p2);
    try std.testing.expect(writer.getPublisher() == publisher);
    try std.testing.expect(reader_alpha.getSubscriber() == subscriber_alpha);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.best_effort, writer.getQos().reliability.kind);
    const readers = try subscriber_alpha.getDataReaders(std.testing.allocator);
    defer std.testing.allocator.free(readers);
    try std.testing.expectEqual(@as(usize, 1), readers.len);
    try std.testing.expect(readers[0] == reader_alpha);

    try writer.enable();
    try pumpUntilMatched(writer, reader_alpha, &p1, &p2, 3000);
    try std.testing.expectEqual(@as(usize, 0), reader_beta.matched.items.len);

    const payload = try makePayload(std.testing.allocator, 0x9a);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const received = reader_alpha.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(received.payload);
    try std.testing.expectEqual(@as(u32, 0x9a), try decodePayload(std.testing.allocator, received.payload));
    try std.testing.expect(reader_beta.take(std.testing.allocator) == null);

    try std.testing.expectError(error.ContainsEntities, p1.deletePublisher(publisher));
    publisher.deleteContainedEntities();
    try p1.deletePublisher(publisher);
    subscriber_alpha.deleteContainedEntities();
    try p2.deleteSubscriber(subscriber_alpha);
    subscriber_beta.deleteContainedEntities();
    try p2.deleteSubscriber(subscriber_beta);
}

test "read_next_instance_w_condition filters instances" {
    const pred = struct {
        fn matches(_: ?*anyopaque, payload: []const u8) bool {
            return payload.len >= 4 and payload[0] == 'a';
        }
    }.matches;

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 228,
        .name = "instance-condition-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 228,
        .name = "instance-condition-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/instance-condition", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    const reader = try p2.createReader("ddsz/instance-condition", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const key_a = [_]u8{0xa1} ** 16;
    const key_b = [_]u8{0xb2} ** 16;
    const key_c = [_]u8{0xc3} ** 16;
    try writer.writeKeyed("aaaa", key_a);
    try writer.writeKeyed("bbbb", key_b);
    try writer.writeKeyed("aaab", key_a);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    var condition = ddsz.dds.waitset.QueryCondition{
        .reader = reader,
        .predicate = pred,
    };
    const first = reader.takeNextInstanceWithCondition(std.testing.allocator, null, &condition) orelse
        return error.Timeout;
    defer std.testing.allocator.free(first.payload);
    try std.testing.expectEqualStrings("aaaa", first.payload);
    try std.testing.expectEqualSlices(u8, &key_a, &first.key_hash.?);
    try std.testing.expect(reader.takeNextInstanceWithCondition(
        std.testing.allocator,
        first.key_hash.?,
        &condition,
    ) == null);

    try writer.writeKeyed("accc", key_c);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const read_a = reader.readNextInstanceWithCondition(std.testing.allocator, null, &condition) orelse
        return error.Timeout;
    defer std.testing.allocator.free(read_a.payload);
    try std.testing.expectEqualStrings("aaab", read_a.payload);
    try std.testing.expectEqualSlices(u8, &key_a, &read_a.key_hash.?);
    const read_c = reader.readNextInstanceWithCondition(
        std.testing.allocator,
        read_a.key_hash.?,
        &condition,
    ) orelse return error.Timeout;
    defer std.testing.allocator.free(read_c.payload);
    try std.testing.expectEqualStrings("accc", read_c.payload);
    try std.testing.expectEqualSlices(u8, &key_c, &read_c.key_hash.?);
}

test "discovered topics expose endpoint QoS" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 227,
        .name = "topic-qos-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 227,
        .name = "topic-qos-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    _ = try p1.createWriter("ddsz/topic-qos", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .transport_priority = 4,
            .topic_data = "meta",
        },
    });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const topics = try p2.discoveredTopics(std.testing.allocator);
    defer ddsz.Participant.freeDiscoveredTopics(std.testing.allocator, topics);
    var found = false;
    for (topics) |topic| {
        if (!std.mem.eql(u8, topic.name, "ddsz/topic-qos")) continue;
        found = true;
        try std.testing.expectEqual(@as(usize, 1), topic.writer_count);
        try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, topic.reliability);
        try std.testing.expectEqual(@as(i32, 8), topic.history_depth);
        try std.testing.expectEqual(@as(i32, 4), topic.transport_priority);
        try std.testing.expectEqualStrings("meta", topic.topic_data);
    }
    try std.testing.expect(found);

    const single = (try p2.findTopic(std.testing.allocator, "ddsz/topic-qos")) orelse
        return error.MissingTopic;
    defer {
        std.testing.allocator.free(single.name);
        std.testing.allocator.free(single.type_name);
        if (single.topic_data.len != 0) std.testing.allocator.free(single.topic_data);
    }
    try std.testing.expectEqual(@as(i32, 4), single.transport_priority);
}

test "reader data lifecycle autopurges disposed samples" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 163,
        .name = "autopurge-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 163,
        .name = "autopurge-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/autopurge", "KeySample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .writer_data_lifecycle = .{ .autodispose_unregistered_instances = false },
        },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).init(&p2, "ddsz/autopurge", "KeySample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .reader_data_lifecycle = .{ .autopurge_disposed_samples_delay = types.Duration.fromMillis(50) },
        },
        .with_key = true,
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const sample = KeySample{ .id = 5, .value = 50 };
    try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var value: KeySample = undefined;
    try std.testing.expect(try reader.take(&value));

    try writer.dispose(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 600 * std.time.ns_per_ms);
    // The dispose control sample has exceeded the 50 ms autopurge delay and
    // is removed before it can be taken.
    try std.testing.expect(reader.local.take(std.testing.allocator) == null);
}

test "lifespan drops late samples at the reader" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 122,
        .name = "lifespan-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 122,
        .name = "lifespan-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/lifespan-late", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .lifespan = ddsz.Duration.fromMillis(100),
        },
    });
    const reader = try p2.createReader("ddsz/lifespan-late", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // A sample whose source timestamp is already older than the lifespan is
    // dropped at the reader.
    const now = types.Timestamp.now();
    writer.setSourceTimestamp(.{ .seconds = now.seconds - 1, .fraction = now.fraction });
    const stale = try makePayload(std.testing.allocator, 1);
    defer std.testing.allocator.free(stale);
    try writer.write(stale);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expect(reader.take(std.testing.allocator) == null);

    writer.setSourceTimestamp(null);
    const fresh = try makePayload(std.testing.allocator, 2);
    defer std.testing.allocator.free(fresh);
    try writer.write(fresh);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqual(@as(u32, 2), try decodePayload(std.testing.allocator, sample.payload));
}

test "participant user data is announced to peers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 123,
        .name = "userdata-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .user_data = &.{ 0xaa, 0xbb, 0xcc },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 123,
        .name = "userdata-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const peers = try p2.snapshotParticipants(std.testing.allocator);
    defer std.testing.allocator.free(peers);
    var found = false;
    for (peers) |peer| {
        if (peer.guid_prefix.eql(p1.guid_prefix)) {
            try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb, 0xcc }, peer.userData());
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "endpoint snapshots expose discovered QoS" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 124,
        .name = "snap-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 124,
        .name = "snap-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/snap", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .partition = "alpha,beta",
            .deadline = ddsz.Duration.fromMillis(250),
            .lifespan = ddsz.Duration.fromMillis(2000),
        },
    });
    const reader = try p2.createReader("ddsz/snap", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "beta" },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const reader_snapshot = try p1.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, reader_snapshot);
    var found_reader = false;
    for (reader_snapshot) |endpoint| {
        if (endpoint.kind != .reader) continue;
        if (!std.mem.eql(u8, endpoint.topic_name, "ddsz/snap")) continue;
        try std.testing.expectEqualStrings("beta", endpoint.partition);
        try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.best_effort, endpoint.reliability);
        try std.testing.expect(endpoint.unicast != null);
        found_reader = true;
    }
    try std.testing.expect(found_reader);

    const writer_snapshot = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, writer_snapshot);
    var found_writer = false;
    for (writer_snapshot) |endpoint| {
        if (endpoint.kind != .writer) continue;
        if (!std.mem.eql(u8, endpoint.topic_name, "ddsz/snap")) continue;
        try std.testing.expectEqualStrings("alpha,beta", endpoint.partition);
        try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, endpoint.reliability);
        try std.testing.expectEqual(@as(i64, 250 * std.time.ns_per_ms), endpoint.deadline.toNanos());
        try std.testing.expectEqual(@as(i64, 2000 * std.time.ns_per_ms), endpoint.lifespan.toNanos());
        found_writer = true;
    }
    try std.testing.expect(found_writer);
}

test "writer liveliness lost status fires without assertions" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 125,
        .name = "lost-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 125,
        .name = "lost-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const liveliness = ddsz.dds.qos.Liveliness{
        .kind = .manual_by_topic,
        .lease_duration = ddsz.Duration.fromMillis(100),
    };
    const writer = try p1.createWriter("ddsz/lost", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .liveliness = liveliness },
    });
    const reader = try p2.createReader("ddsz/lost", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .liveliness = liveliness },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // No writes and no assertions: the writer misses its own lease.
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const writer_status = writer.readStatus();
    try std.testing.expect(writer_status.liveliness_lost.total_count >= 1);
    try std.testing.expect((writer_status.pending & (1 << @intFromEnum(ddsz.StatusKind.liveliness_lost))) != 0);
}

test "next instance iteration walks keyed instances" {
    const KeySample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 126,
        .name = "next-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 126,
        .name = "next-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeySample, &.{"id"}).init(&p1, "ddsz/next", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeySample).init(&p2, "ddsz/next", "KeySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const handle_a = try writer.keyHash(.{ .id = 1, .value = 0 });
    const handle_b = try writer.keyHash(.{ .id = 2, .value = 0 });

    try writer.writeKeyed(.{ .id = 1, .value = 1 });
    try writer.writeKeyed(.{ .id = 2, .value = 2 });
    try writer.writeKeyed(.{ .id = 1, .value = 3 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    var value: KeySample = undefined;
    try std.testing.expect(try reader.takeNextInstance(&value, null));
    try std.testing.expectEqual(@as(u32, 1), value.id);
    try std.testing.expectEqual(@as(u32, 1), value.value);

    try std.testing.expect(try reader.takeNextInstance(&value, handle_a));
    try std.testing.expectEqual(@as(u32, 2), value.id);
    try std.testing.expectEqual(@as(u32, 2), value.value);

    try std.testing.expect(try reader.takeNextInstance(&value, handle_b));
    try std.testing.expectEqual(@as(u32, 1), value.id);
    try std.testing.expectEqual(@as(u32, 3), value.value);

    try std.testing.expect(!(try reader.takeNextInstance(&value, null)));
}

test "key-only SEDP dispose removes the remote endpoint" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 127,
        .name = "dispose-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 127,
        .name = "dispose-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/dispose", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/dispose", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);
    try std.testing.expectEqual(@as(usize, 1), p2.remoteEndpointCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    // Build a key-only SEDP dispose for the discovered writer.
    const allocator = std.testing.allocator;
    var qos_buf: std.ArrayList(u8) = .empty;
    defer qos_buf.deinit(allocator);
    var qos_builder = ddsz.rtps.parameter.Builder.init(allocator, &qos_buf, .little);
    try qos_builder.addRaw(ddsz.rtps.parameter.PID_STATUS_INFO, &ddsz.rtps.parameter.statusInfoBytes(3));
    try qos_builder.addGuid(ddsz.rtps.parameter.PID_KEY_HASH, writer.guid);
    try qos_builder.addSentinel();

    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, p1.guid_prefix, .little);
    try builder.addData(
        types.EntityId.unknown,
        types.EntityId.sedp_publications_writer,
        types.SequenceNumber.fromI64(99),
        qos_buf.items,
        &.{},
        true,
    );

    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    try sock.sendTo(.{ .ip = p2.local_ip, .port = p2.ports.unicast_metatraffic }, packet.items);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);

    try std.testing.expectEqual(@as(usize, 0), p2.remoteEndpointCount());
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
    try std.testing.expectEqual(@as(u64, 0), reader.readStatus().subscription_matched.current_count);
}

test "one datagram carrying DATA from two writers delivers both" {
    // The receive path batches consecutive user DATA submessages from one
    // writer under a single participant-lock hold. A datagram that switches
    // writers must flush the first batch and start a new one without losing
    // either sample.
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 129,
        .name = "two-writer-source",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 129,
        .name = "two-writer-sink",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer_a = try p1.createWriter("ddsz/two-writers-a", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const writer_b = try p1.createWriter("ddsz/two-writers-b", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader_a = try p2.createReader("ddsz/two-writers-a", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader_b = try p2.createReader("ddsz/two-writers-b", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer_a, reader_a, &p1, &p2, 3000);
    try pumpUntilMatched(writer_b, reader_b, &p1, &p2, 3000);

    const allocator = std.testing.allocator;
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, p1.guid_prefix, .little);
    const payload_a = [_]u8{ 0, 1, 0, 0, 'a', 'a', 'a', 'a' };
    const payload_b = [_]u8{ 0, 1, 0, 0, 'b', 'b', 'b', 'b' };
    try builder.addData(types.EntityId.unknown, writer_a.guid.entity, types.SequenceNumber.fromI64(1), null, &payload_a, false);
    try builder.addData(types.EntityId.unknown, writer_b.guid.entity, types.SequenceNumber.fromI64(1), null, &payload_b, false);

    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    try sock.sendTo(.{ .ip = p2.local_ip, .port = p2.ports.unicast_user }, packet.items);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);

    const sample_a = reader_a.take(allocator) orelse return error.MissingSample;
    defer allocator.free(sample_a.payload);
    try std.testing.expectEqualSlices(u8, &payload_a, sample_a.payload);
    const sample_b = reader_b.take(allocator) orelse return error.MissingSample;
    defer allocator.free(sample_b.payload);
    try std.testing.expectEqualSlices(u8, &payload_b, sample_b.payload);
}

test "destroying a local endpoint announces SEDP dispose" {
    const DestroySample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 128,
        .name = "destroy-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 128,
        .name = "destroy-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(DestroySample).init(&p1, "ddsz/destroy", "DestroySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    var reader = try ddsz.TypedReader(DestroySample).init(&p2, "ddsz/destroy", "DestroySample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);
    try std.testing.expectEqual(@as(usize, 1), p2.remoteEndpointCount());

    writer.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), p2.remoteEndpointCount());
    try std.testing.expectEqual(@as(usize, 0), reader.local.matchedCount());

    reader.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), p1.remoteEndpointCount());
}

test "SEDP QoS update removes an incompatible match" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 129,
        .name = "reconcile-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 129,
        .name = "reconcile-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/reconcile", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/reconcile", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);

    // Re-announce the same reader with a QoS the writer cannot satisfy.
    const allocator = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try ddsz.discovery.sedp.writeEndpointData(allocator, &payload, .{
        .guid = reader.guid,
        .participant_guid = ddsz.Guid.init(p2.guid_prefix, ddsz.EntityId.participant),
        .kind = .reader,
        .topic_name = "ddsz/reconcile",
        .type_name = "TestSample",
        .qos = .{ .reliability = .{ .kind = .reliable } },
        .unicast_locator = ddsz.Locator.udpV4(p2.local_ip, p2.ports.unicast_user),
    });

    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, p2.guid_prefix, .little);
    try builder.addData(
        ddsz.EntityId.unknown,
        ddsz.EntityId.sedp_subscriptions_writer,
        ddsz.SequenceNumber.fromI64(99),
        null,
        payload.items,
        false,
    );

    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    try sock.sendTo(.{ .ip = p1.local_ip, .port = p1.ports.unicast_metatraffic }, packet.items);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);

    try std.testing.expectEqual(@as(usize, 0), writer.matched.items.len);
    const status = writer.readStatus();
    try std.testing.expect(status.offered_incompatible_qos.total_count >= 1);
    try std.testing.expectEqual(ddsz.dds.qos.policy_id.reliability, status.offered_incompatible_qos.last_policy_id);
}

test "builtin readers report participants and endpoints" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 130,
        .name = "builtin-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
        .user_data = &.{ 0x11, 0x22 },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 130,
        .name = "builtin-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    const participant_reader = try p2.createBuiltinReader(.participant);
    const topic_reader = try p2.createBuiltinReader(.topic);
    const publication_reader = try p2.createBuiltinReader(.publication);
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const participant_sample = participant_reader.take() orelse return error.Timeout;
    defer ddsz.dds.builtin.freeSample(std.testing.allocator, participant_sample);
    try std.testing.expect(participant_sample == .participant);
    try std.testing.expect(participant_sample.participant.guid_prefix.eql(p1.guid_prefix));
    try std.testing.expectEqualStrings("builtin-writer", participant_sample.participant.name);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22 }, participant_sample.participant.user_data);
    try std.testing.expect(participant_sample.participant.alive);

    const writer = try p1.createWriter("ddsz/builtin", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .partition = "alpha,beta" },
    });
    const writer_guid = writer.guid;
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const topic_sample = topic_reader.take() orelse return error.Timeout;
    defer ddsz.dds.builtin.freeSample(std.testing.allocator, topic_sample);
    try std.testing.expect(topic_sample == .topic);
    try std.testing.expectEqualStrings("ddsz/builtin", topic_sample.topic.name);
    try std.testing.expectEqualStrings("TestSample", topic_sample.topic.type_name);
    try std.testing.expect(topic_sample.topic.alive);

    const endpoint_sample = publication_reader.take() orelse return error.Timeout;
    defer ddsz.dds.builtin.freeSample(std.testing.allocator, endpoint_sample);
    try std.testing.expect(endpoint_sample == .publication);
    try std.testing.expectEqualStrings("ddsz/builtin", endpoint_sample.publication.topic_name);
    try std.testing.expectEqualStrings("TestSample", endpoint_sample.publication.type_name);
    try std.testing.expectEqualStrings("alpha,beta", endpoint_sample.publication.partition);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, endpoint_sample.publication.reliability);
    try std.testing.expect(endpoint_sample.publication.alive);

    p1.destroyWriter(writer);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const dispose_sample = publication_reader.take() orelse return error.Timeout;
    defer ddsz.dds.builtin.freeSample(std.testing.allocator, dispose_sample);
    try std.testing.expect(dispose_sample == .publication);
    try std.testing.expect(dispose_sample.publication.guid.eql(writer_guid));
    try std.testing.expect(!dispose_sample.publication.alive);

    // The last remote endpoint on the topic is gone, so DCPSTopic disposes it.
    const topic_dispose = topic_reader.take() orelse return error.Timeout;
    defer ddsz.dds.builtin.freeSample(std.testing.allocator, topic_dispose);
    try std.testing.expect(topic_dispose == .topic);
    try std.testing.expectEqualStrings("ddsz/builtin", topic_dispose.topic.name);
    try std.testing.expect(!topic_dispose.topic.alive);
}

test "runtime QoS updates rematch endpoints" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 131,
        .name = "setqos-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 131,
        .name = "setqos-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/setqos", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "alpha" },
    });
    const reader = try p2.createReader("ddsz/setqos", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "beta" },
    });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());

    var writer_qos = ddsz.dds.qos.WriterQos{
        .reliability = .{ .kind = .best_effort },
        .partition = "beta",
    };
    try writer.setQos(writer_qos);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    writer_qos.partition = "gamma";
    try writer.setQos(writer_qos);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());

    const reader_qos = ddsz.dds.qos.ReaderQos{
        .reliability = .{ .kind = .best_effort },
        .partition = "gamma",
    };
    try reader.setQos(reader_qos);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
}

test "wait for historical data waits for transient-local replay" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 132,
        .name = "hist-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 132,
        .name = "hist-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const qos = ddsz.dds.qos.WriterQos{
        .reliability = .{ .kind = .reliable },
        .durability = .{ .kind = .transient_local },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    const writer = try p1.createWriter("ddsz/hist", "TestSample", .{ .qos = qos });
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }

    const reader = try p2.createReader("ddsz/hist", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });

    // Step only the reader side so p1 does not replay yet.
    const match_deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline and reader.matchedCount() == 0) {
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
    try std.testing.expect(!reader.waitForHistoricalData(100));

    // Once both sides run, p1 replays history and sends a heartbeat.
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(reader.waitForHistoricalData(1000));

    var count: usize = 0;
    while (reader.take(std.testing.allocator)) |sample| {
        std.testing.allocator.free(sample.payload);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "sample info ranks count same and other instances" {
    const RankSample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 133,
        .name = "rank-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 133,
        .name = "rank-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(RankSample, &.{"id"}).init(&p1, "ddsz/rank", "RankSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(RankSample).init(&p2, "ddsz/rank", "RankSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const order = [_]RankSample{
        .{ .id = 1, .value = 1 },
        .{ .id = 2, .value = 2 },
        .{ .id = 1, .value = 3 },
        .{ .id = 2, .value = 4 },
        .{ .id = 1, .value = 5 },
    };
    for (order) |sample| try writer.writeKeyed(sample);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const expected = [_]struct { sample: u32, instance: u32 }{
        .{ .sample = 2, .instance = 1 },
        .{ .sample = 1, .instance = 1 },
        .{ .sample = 1, .instance = 1 },
        .{ .sample = 0, .instance = 1 },
        .{ .sample = 0, .instance = 0 },
    };
    for (expected, 0..) |want, i| {
        const sample = reader.local.take(std.testing.allocator) orelse return error.Timeout;
        defer std.testing.allocator.free(sample.payload);
        const hdr = try ddsz.cdr.parseEncapsulation(sample.payload);
        var dec = ddsz.cdr.Decoder.initWithVersion(
            sample.payload[ddsz.cdr.ENCAPSULATION_SIZE..],
            hdr.representation.endian(),
            hdr.representation.version(),
        );
        const decoded = try dec.read(RankSample);
        try std.testing.expectEqual(order[i].value, decoded.value);
        try std.testing.expectEqual(want.sample, sample.sample_rank);
        try std.testing.expectEqual(want.instance, sample.instance_rank);
    }
}

test "keep_all history replays every sample" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 134,
        .name = "keepall-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 134,
        .name = "keepall-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const keep_all = try p1.createWriter("ddsz/keepall", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_all },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    var i: u32 = 0;
    while (i < 5) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try keep_all.write(payload);
    }
    const all_reader = try p2.createReader("ddsz/keepall", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    try pumpUntilMatched(keep_all, all_reader, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    var count: u32 = 0;
    while (all_reader.take(std.testing.allocator)) |sample| {
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqual(count, try decodePayload(std.testing.allocator, sample.payload));
        count += 1;
    }
    try std.testing.expectEqual(@as(u32, 5), count);

    // keep_last depth 2 retains only the newest two samples.
    const keep_last = try p1.createWriter("ddsz/keeplast", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 2 },
        },
    });
    i = 0;
    while (i < 5) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try keep_last.write(payload);
    }
    const last_reader = try p2.createReader("ddsz/keeplast", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    try pumpUntilMatched(keep_last, last_reader, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    count = 0;
    while (last_reader.take(std.testing.allocator)) |sample| {
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqual(@as(u32, 3 + count), try decodePayload(std.testing.allocator, sample.payload));
        count += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), count);
}

test "key-only SPDP dispose removes the participant" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 135,
        .name = "spdp-dispose-a",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 135,
        .name = "spdp-dispose-b",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);
    try std.testing.expectEqual(@as(usize, 1), p2.participantCount());

    const writer = try p1.createWriter("ddsz/spdp-dispose", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/spdp-dispose", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);
    try std.testing.expectEqual(@as(usize, 1), p2.remoteEndpointCount());

    const allocator = std.testing.allocator;
    var qos_buf: std.ArrayList(u8) = .empty;
    defer qos_buf.deinit(allocator);
    var qos_builder = ddsz.rtps.parameter.Builder.init(allocator, &qos_buf, .little);
    try qos_builder.addRaw(ddsz.rtps.parameter.PID_STATUS_INFO, &ddsz.rtps.parameter.statusInfoBytes(3));
    try qos_builder.addGuid(
        ddsz.rtps.parameter.PID_KEY_HASH,
        ddsz.Guid.init(p1.guid_prefix, ddsz.EntityId.participant),
    );
    try qos_builder.addSentinel();

    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, p1.guid_prefix, .little);
    try builder.addData(
        ddsz.EntityId.unknown,
        ddsz.EntityId.spdp_writer,
        ddsz.SequenceNumber.fromI64(99),
        qos_buf.items,
        &.{},
        true,
    );

    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    try sock.sendTo(.{ .ip = p2.local_ip, .port = p2.ports.unicast_metatraffic }, packet.items);
    try pump(&p1, &p2, types.monotonicNanos() + 150 * std.time.ns_per_ms);

    try std.testing.expectEqual(@as(usize, 0), p2.participantCount());
    try std.testing.expectEqual(@as(usize, 0), p2.remoteEndpointCount());
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
}

test "instance generations drive SampleInfo generation ranks" {
    const GenSample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 136,
        .name = "gen-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 136,
        .name = "gen-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(GenSample, &.{"id"}).init(&p1, "ddsz/gen", "GenSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(GenSample).init(&p2, "ddsz/gen", "GenSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .with_key = true,
    });
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    const first = GenSample{ .id = 1, .value = 1 };
    const second = GenSample{ .id = 1, .value = 2 };
    try writer.writeKeyed(first);
    try writer.dispose(first);
    try writer.writeKeyed(second);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const sample1 = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample1.payload);
    try std.testing.expect(sample1.valid);
    try std.testing.expectEqual(@as(i32, 0), sample1.absolute_generation_rank);
    try std.testing.expectEqual(@as(i32, 1), sample1.generation_rank);

    const dispose_sample = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(dispose_sample.payload);
    try std.testing.expect(!dispose_sample.valid);
    try std.testing.expectEqual(@as(i32, 0), dispose_sample.absolute_generation_rank);

    const sample2 = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample2.payload);
    try std.testing.expect(sample2.valid);
    try std.testing.expectEqual(@as(i32, 1), sample2.absolute_generation_rank);
    try std.testing.expectEqual(@as(i32, 0), sample2.generation_rank);
}

test "reader resource limits reject extra instances and samples" {
    const LimitSample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 137,
        .name = "limit-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 137,
        .name = "limit-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(LimitSample, &.{"id"}).init(&p1, "ddsz/limit", "LimitSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(LimitSample).init(&p2, "ddsz/limit", "LimitSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .resource_limits = .{ .max_samples = 100, .max_instances = 1, .max_samples_per_instance = 1 },
        },
        .with_key = true,
    });
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    try writer.writeKeyed(.{ .id = 1, .value = 1 });
    try writer.writeKeyed(.{ .id = 2, .value = 2 });
    try writer.writeKeyed(.{ .id = 1, .value = 3 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const status = reader.local.readStatus();
    try std.testing.expectEqual(@as(u64, 2), status.sample_rejected.total_count);
    try std.testing.expect((status.pending & (1 << @intFromEnum(ddsz.StatusKind.sample_rejected))) != 0);
    try std.testing.expectEqual(
        ddsz.dds.status.SampleRejectedReason.rejected_by_samples_per_instance_limit,
        status.sample_rejected.last_reason,
    );
    const rejected_handle = try writer.keyHash(.{ .id = 1, .value = 0 });
    try std.testing.expectEqualSlices(u8, &rejected_handle, &status.sample_rejected.last_instance_handle);

    var count: usize = 0;
    while (reader.local.take(std.testing.allocator)) |sample| {
        defer std.testing.allocator.free(sample.payload);
        count += 1;
        const hdr = try ddsz.cdr.parseEncapsulation(sample.payload);
        var dec = ddsz.cdr.Decoder.initWithVersion(
            sample.payload[ddsz.cdr.ENCAPSULATION_SIZE..],
            hdr.representation.endian(),
            hdr.representation.version(),
        );
        const decoded = try dec.read(LimitSample);
        try std.testing.expectEqual(@as(u32, 1), decoded.id);
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

const ListenerCounters = struct {
    publication_matched: usize = 0,
    subscription_matched: usize = 0,
    sample_rejected: usize = 0,
    deadline_missed: usize = 0,
    data_available: usize = 0,
};

fn onDataAvailableCount(context: ?*anyopaque, reader: *ddsz.dds.participant.LocalReader) void {
    _ = reader;
    const counters: *ListenerCounters = @ptrCast(@alignCast(context.?));
    counters.data_available += 1;
}

fn onPublicationMatched(context: ?*anyopaque, writer: *ddsz.dds.participant.LocalWriter, st: ddsz.dds.status.MatchedStatus) void {
    _ = writer;
    _ = st;
    const counters: *ListenerCounters = @ptrCast(@alignCast(context.?));
    counters.publication_matched += 1;
}

fn onSubscriptionMatched(context: ?*anyopaque, reader: *ddsz.dds.participant.LocalReader, st: ddsz.dds.status.MatchedStatus) void {
    _ = reader;
    _ = st;
    const counters: *ListenerCounters = @ptrCast(@alignCast(context.?));
    counters.subscription_matched += 1;
}

fn onSampleRejected(context: ?*anyopaque, reader: *ddsz.dds.participant.LocalReader, st: ddsz.dds.status.SampleRejectedStatus) void {
    _ = reader;
    _ = st;
    const counters: *ListenerCounters = @ptrCast(@alignCast(context.?));
    counters.sample_rejected += 1;
}

fn onRequestedDeadlineMissed(context: ?*anyopaque, reader: *ddsz.dds.participant.LocalReader, st: ddsz.dds.status.DeadlineMissedStatus) void {
    _ = reader;
    _ = st;
    const counters: *ListenerCounters = @ptrCast(@alignCast(context.?));
    counters.deadline_missed += 1;
}

test "status listeners fire outside the participant lock" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 138,
        .name = "listener-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 138,
        .name = "listener-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/listener", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .deadline = ddsz.Duration.fromMillis(100),
        },
    });
    const reader = try p2.createReader("ddsz/listener", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .deadline = ddsz.Duration.fromMillis(100),
            .resource_limits = .{ .max_samples = 1, .max_instances = 1, .max_samples_per_instance = 1 },
        },
    });

    var counters = ListenerCounters{};
    writer.setListener(.{ .context = &counters, .on_publication_matched = onPublicationMatched });
    reader.setListener(.{
        .context = &counters,
        .on_subscription_matched = onSubscriptionMatched,
        .on_sample_rejected = onSampleRejected,
        .on_requested_deadline_missed = onRequestedDeadlineMissed,
    });

    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);
    try std.testing.expect(counters.publication_matched >= 1);
    try std.testing.expect(counters.subscription_matched >= 1);

    var i: u32 = 0;
    while (i < 2) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    try std.testing.expect(counters.sample_rejected >= 1);
    try std.testing.expect(counters.deadline_missed >= 1);
}

test "one writer delivers to forty readers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 139,
        .name = "many-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 139,
        .name = "many-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/many", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    var readers: [40]*ddsz.dds.participant.LocalReader = undefined;
    for (&readers) |*slot| {
        slot.* = try p2.createReader("ddsz/many", "TestSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
    }

    const match_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matched.items.len == readers.len) break;
    }
    try std.testing.expectEqual(readers.len, writer.matched.items.len);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const payload = try makePayload(std.testing.allocator, 7);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    var delivered: usize = 0;
    for (readers) |reader| {
        const sample = reader.take(std.testing.allocator) orelse continue;
        std.testing.allocator.free(sample.payload);
        delivered += 1;
    }
    try std.testing.expectEqual(readers.len, delivered);
}

test "participant dispose removes more than 64 endpoints" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 140,
        .name = "bulk-dispose-a",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 140,
        .name = "bulk-dispose-b",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/bulk", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    var readers: [70]*ddsz.dds.participant.LocalReader = undefined;
    for (&readers) |*slot| {
        slot.* = try p2.createReader("ddsz/bulk", "TestSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
    }

    const match_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matched.items.len == readers.len) break;
    }
    try std.testing.expectEqual(readers.len, writer.matched.items.len);
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 1), p2.remoteEndpointCount());
    for (readers) |reader| {
        try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
    }

    const allocator = std.testing.allocator;
    var qos_buf: std.ArrayList(u8) = .empty;
    defer qos_buf.deinit(allocator);
    var qos_builder = ddsz.rtps.parameter.Builder.init(allocator, &qos_buf, .little);
    try qos_builder.addRaw(ddsz.rtps.parameter.PID_STATUS_INFO, &ddsz.rtps.parameter.statusInfoBytes(3));
    try qos_builder.addGuid(
        ddsz.rtps.parameter.PID_KEY_HASH,
        ddsz.Guid.init(p1.guid_prefix, ddsz.EntityId.participant),
    );
    try qos_builder.addSentinel();

    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, p1.guid_prefix, .little);
    try builder.addData(
        ddsz.EntityId.unknown,
        ddsz.EntityId.spdp_writer,
        ddsz.SequenceNumber.fromI64(99),
        qos_buf.items,
        &.{},
        true,
    );

    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    try sock.sendTo(.{ .ip = p2.local_ip, .port = p2.ports.unicast_metatraffic }, packet.items);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    try std.testing.expectEqual(@as(usize, 0), p2.participantCount());
    try std.testing.expectEqual(@as(usize, 0), p2.remoteEndpointCount());
    for (readers) |reader| {
        try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
    }
}

test "durability service history exceeds writer history for replay" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 141,
        .name = "dsvc-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 141,
        .name = "dsvc-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/dsvc", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 2 },
            .durability_service = .{
                .enabled = true,
                .history = .{ .kind = .keep_last, .depth = 5 },
                .max_samples = 64,
            },
        },
    });
    var i: u32 = 0;
    while (i < 5) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    const reader = try p2.createReader("ddsz/dsvc", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    var count: u32 = 0;
    while (reader.take(std.testing.allocator)) |sample| {
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqual(count, try decodePayload(std.testing.allocator, sample.payload));
        count += 1;
    }
    try std.testing.expectEqual(@as(u32, 5), count);

    const snapshot = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, snapshot);
    var found = false;
    for (snapshot) |endpoint| {
        if (endpoint.kind != .writer) continue;
        if (!std.mem.eql(u8, endpoint.topic_name, "ddsz/dsvc")) continue;
        try std.testing.expect(endpoint.durability_service.enabled);
        try std.testing.expectEqual(@as(i32, 5), endpoint.durability_service.history.depth);
        found = true;
    }
    try std.testing.expect(found);
}

test "listener does not fire for rejected samples" {
    const RejectSample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 142,
        .name = "reject-listener-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 142,
        .name = "reject-listener-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(RejectSample, &.{"id"}).init(&p1, "ddsz/reject-listener", "RejectSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(RejectSample).init(&p2, "ddsz/reject-listener", "RejectSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .resource_limits = .{ .max_samples = 10, .max_instances = 1, .max_samples_per_instance = 1 },
        },
        .with_key = true,
    });
    var counters = ListenerCounters{};
    reader.local.setListener(.{ .context = &counters, .on_data_available = onDataAvailableCount });
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);

    try writer.writeKeyed(.{ .id = 1, .value = 1 });
    try writer.writeKeyed(.{ .id = 1, .value = 2 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    try std.testing.expectEqual(@as(usize, 1), counters.data_available);
    try std.testing.expect(reader.local.readStatus().sample_rejected.total_count >= 1);
}

test "manual-by-participant liveliness expires without updates" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 108,
        .name = "manual-liv-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 108,
        .name = "manual-liv-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/manual-liv", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .liveliness = .{ .kind = .manual_by_participant, .lease_duration = ddsz.Duration.fromMillis(300) },
        },
    });
    const reader = try p2.createReader("ddsz/manual-liv", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .liveliness = .{ .kind = .manual_by_participant, .lease_duration = ddsz.Duration.fromMillis(300) },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const alive_deadline = types.monotonicNanos() + 600 * std.time.ns_per_ms;
    while (types.monotonicNanos() < alive_deadline) {
        try p1.step(5);
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 1), reader.matched.items.len);

    p1.config.pmd_enabled = false;
    const expire_deadline = types.monotonicNanos() + 800 * std.time.ns_per_ms;
    while (types.monotonicNanos() < expire_deadline and reader.matched.items.len != 0) {
        try p1.step(5);
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 0), reader.matched.items.len);
    try std.testing.expect(reader.livelinessChangedCount() >= 1);
}

test "participant assert_liveliness keeps manual-by-participant writers alive" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 110,
        .name = "assert-liv-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .pmd_enabled = false,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 110,
        .name = "assert-liv-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/assert-liv", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .liveliness = .{ .kind = .manual_by_participant, .lease_duration = ddsz.Duration.fromMillis(300) },
        },
    });
    const reader = try p2.createReader("ddsz/assert-liv", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .liveliness = .{ .kind = .manual_by_participant, .lease_duration = ddsz.Duration.fromMillis(300) },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // Without PMD traffic only the explicit participant assertion keeps the
    // writer alive past its 300 ms lease.
    var next_assert = types.monotonicNanos();
    const deadline = types.monotonicNanos() + 700 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p1.step(2);
        try p2.step(2);
        const now = types.monotonicNanos();
        if (now >= next_assert) {
            try p1.assertLiveliness();
            next_assert = now + 100 * std.time.ns_per_ms;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), reader.matched.items.len);
}

test "automatic liveliness follows participant announcements" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 111,
        .name = "auto-liv-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 111,
        .name = "auto-liv-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/auto-liv", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .liveliness = .{ .kind = .automatic, .lease_duration = ddsz.Duration.fromMillis(300) },
        },
    });
    const reader = try p2.createReader("ddsz/auto-liv", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .liveliness = .{ .kind = .automatic, .lease_duration = ddsz.Duration.fromMillis(300) },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // Participant announcements assert automatic writer liveliness, so the
    // match survives well past the 300 ms writer lease.
    const alive_deadline = types.monotonicNanos() + 700 * std.time.ns_per_ms;
    while (types.monotonicNanos() < alive_deadline) {
        try p1.step(2);
        try p2.step(2);
    }
    try std.testing.expectEqual(@as(usize, 1), reader.matched.items.len);

    // Once the writer's participant stops sending traffic the reader expires
    // the writer after the lease.
    const expire_deadline = types.monotonicNanos() + 900 * std.time.ns_per_ms;
    while (types.monotonicNanos() < expire_deadline and reader.matched.items.len != 0) {
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 0), reader.matched.items.len);
    try std.testing.expect(reader.livelinessChangedCount() >= 1);
}

test "wait set triggers on reader and guard conditions" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 109,
        .name = "waitset-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 109,
        .name = "waitset-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/waitset", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/waitset", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });

    var read_condition = ddsz.ReadCondition.init(reader);
    var guard = try ddsz.GuardCondition.init();
    defer guard.deinit();
    var wait_set = ddsz.WaitSet.init(std.testing.allocator);
    defer wait_set.deinit();
    try wait_set.add(.{ .reader = &read_condition });
    try wait_set.add(.{ .guard = &guard });

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(writer.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 7);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    var triggered = try wait_set.wait(2000);
    try std.testing.expectEqual(@as(usize, 1), triggered.len);
    try std.testing.expect(triggered[0] == .reader);

    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    std.testing.allocator.free(sample.payload);
    triggered = try wait_set.wait(50);
    try std.testing.expectEqual(@as(usize, 0), triggered.len);

    guard.setTriggerValue(true);
    triggered = try wait_set.wait(1000);
    try std.testing.expectEqual(@as(usize, 1), triggered.len);
    try std.testing.expect(triggered[0] == .guard);

    guard.setTriggerValue(false);
    triggered = try wait_set.wait(50);
    try std.testing.expectEqual(@as(usize, 0), triggered.len);
}

test "drainSeqStats resets per-instance accounting" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 143,
        .name = "drain-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 143,
        .name = "drain-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/drain", "DrainSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/drain", "DrainSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 2 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // Each round queues exactly the per-instance limit, then drains it. The
    // drained counters must be reset or the next round is rejected.
    var bufs: [2][8]u8 = undefined;
    var payloads: [2][]const u8 = undefined;
    var seq: u32 = 0;
    var last: ddsz.dds.participant.LocalReader.DrainStats = .{ .count = 0, .last_seq = 0, .lost = 0 };
    var round: usize = 0;
    while (round < 2) : (round += 1) {
        for (&bufs, 0..) |*buf, i| {
            std.mem.writeInt(u32, buf[0..4], seq, .little);
            std.mem.writeInt(u32, buf[4..8], 0, .little);
            payloads[i] = buf;
            seq += 1;
        }
        try writer.writeBatch(&payloads);
        try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

        last = reader.drainSeqStats(std.testing.allocator, 0);
        try std.testing.expectEqual(@as(usize, 2), last.count);
        try std.testing.expectEqual(@as(u64, 0), last.lost);
    }
    try std.testing.expectEqual(@as(u32, 3), last.last_seq);
    try std.testing.expectEqual(@as(u64, 0), reader.readStatus().sample_rejected.total_count);
}

test "SEDP endpoint refresh keeps reliable receive state" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 144,
        .name = "refresh-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 144,
        .name = "refresh-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/refresh", "RefreshSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 4 },
        },
    });
    const reader = try p2.createReader("ddsz/refresh", "RefreshSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 4 },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    var value: u32 = 1;
    while (value <= 4) : (value += 1) {
        const payload = try makePayload(std.testing.allocator, value);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var taken: usize = 0;
    while (reader.take(std.testing.allocator)) |sample| {
        defer std.testing.allocator.free(sample.payload);
        taken += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), taken);

    // Re-announce the same writer endpoint, as a periodic SEDP refresh does.
    // The receive window must survive the refresh; otherwise the next
    // heartbeat makes the reader request history it already delivered.
    const allocator = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try ddsz.discovery.sedp.writeEndpointData(allocator, &payload, .{
        .guid = writer.guid,
        .participant_guid = ddsz.Guid.init(p1.guid_prefix, ddsz.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/refresh",
        .type_name = "RefreshSample",
        .qos = writer.qos,
        .unicast_locator = ddsz.Locator.udpV4(p1.local_ip, p1.ports.unicast_user),
    });
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, p1.guid_prefix, .little);
    try builder.addData(
        ddsz.EntityId.unknown,
        ddsz.EntityId.sedp_publications_writer,
        ddsz.SequenceNumber.fromI64(99),
        null,
        payload.items,
        false,
    );
    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    try sock.sendTo(.{ .ip = p2.local_ip, .port = p2.ports.unicast_metatraffic }, packet.items);
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);

    const next = try makePayload(std.testing.allocator, 5);
    defer std.testing.allocator.free(next);
    try writer.write(next);
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    taken = 0;
    while (reader.take(std.testing.allocator)) |sample| {
        defer std.testing.allocator.free(sample.payload);
        taken += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), taken);
}

test "remote endpoint snapshot exposes XTypes type information" {
    const TypeInfoSample = struct { id: u32, name: cdr.Str };
    const minimal = ddsz.dds.xtypes.minimalTypeObject(TypeInfoSample, &.{"id"}).?;
    const complete = ddsz.dds.xtypes.completeTypeObject(TypeInfoSample, &.{"id"}, "TypeInfoSample").?;
    const built = ddsz.dds.xtypes.typeInformationFrom(minimal.slice(), complete.slice());
    const expected_hash = ddsz.dds.xtypes.typeHash(minimal.slice());

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 145,
        .name = "xtypes-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 145,
        .name = "xtypes-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer_guid = ddsz.Guid.init(p1.guid_prefix, ddsz.EntityId.userWriter(1, false));
    const allocator = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try ddsz.discovery.sedp.writeEndpointData(allocator, &payload, .{
        .guid = writer_guid,
        .participant_guid = ddsz.Guid.init(p1.guid_prefix, ddsz.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/xtypes",
        .type_name = "TypeInfoSample",
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .type_information = built.slice(),
        .unicast_locator = ddsz.Locator.udpV4(p1.local_ip, p1.ports.unicast_user),
    });
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, p1.guid_prefix, .little);
    try builder.addData(
        ddsz.EntityId.unknown,
        ddsz.EntityId.sedp_publications_writer,
        ddsz.SequenceNumber.fromI64(77),
        null,
        payload.items,
        false,
    );
    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    try sock.sendTo(.{ .ip = p2.local_ip, .port = p2.ports.unicast_metatraffic }, packet.items);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);

    const infos = try p2.snapshotEndpoints(allocator);
    defer ddsz.Participant.freeEndpointSnapshot(allocator, infos);
    var found = false;
    for (infos) |info| {
        if (!info.guid.eql(writer_guid)) continue;
        found = true;
        try std.testing.expectEqualSlices(u8, built.slice(), info.type_information);
        const parsed = ddsz.dds.xtypes.parseTypeInformation(info.type_information).?;
        try std.testing.expectEqualSlices(u8, &expected_hash, &parsed.minimal.hash.bytes);
    }
    try std.testing.expect(found);
}

test "TypeLookup server returns the requested TypeObject" {
    const OracleSample = struct { key: u32, seq: u32, baggage: [8]u8 };
    const hash = ddsz.dds.xtypes.typeHash(ddsz.dds.xtypes.minimalTypeObject(OracleSample, &.{"key"}).?.slice());

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 146,
        .name = "tl-server",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var writer = try ddsz.KeyedWriter(OracleSample, &.{"key"}).init(&p1, "ddsz/tl", "oracle::OracleSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();

    const allocator = std.testing.allocator;
    const request = ddsz.dds.xtypes.buildTypeLookupRequest(
        [_]u8{0} ** 24,
        "ddsz.test",
        &.{.{ .hash = hash }},
    );
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, ddsz.GuidPrefix.unknown, .little);
    try builder.addData(
        ddsz.EntityId.fromU32(0x000300c4),
        ddsz.EntityId.fromU32(0x000300c3),
        ddsz.SequenceNumber.fromI64(1),
        null,
        request.slice(),
        false,
    );

    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    try sock.sendTo(.{ .ip = p1.local_ip, .port = p1.ports.unicast_user }, packet.items);

    var reply_payload: ?[]u8 = null;
    defer if (reply_payload) |bytes| allocator.free(bytes);
    var buf: [2048]u8 = undefined;
    const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (reply_payload == null and types.monotonicNanos() < deadline) {
        try p1.step(5);
        var source: ddsz.transport.Address = .{};
        while (try sock.recvFrom(&buf, &source)) |len| {
            var msg = ddsz.rtps.wire.Message.parse(buf[0..len]) catch continue;
            while (msg.next() catch null) |sub| {
                if (sub.kind != .data) continue;
                const view = ddsz.rtps.wire.DataView.parse(sub) catch continue;
                if (!view.writer_id.eql(ddsz.EntityId.fromU32(0x000301c3))) continue;
                try std.testing.expectEqual(p1.ports.unicast_metatraffic, source.port);
                reply_payload = try allocator.dupe(u8, view.payload);
                break;
            }
        }
    }
    const payload = reply_payload orelse return error.ReplyTimeout;
    try std.testing.expect(std.mem.indexOf(u8, payload, &hash) != null);
    const minimal = ddsz.dds.xtypes.minimalTypeObject(OracleSample, &.{"key"}).?.slice();
    try std.testing.expect(std.mem.indexOf(u8, payload, minimal) != null);
}

test "TypeLookup client resolves peer type objects" {
    const TypeA = struct { id: u32 };
    const TypeB = struct { id: u32, extra: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 147,
        .name = "tl-client-writer",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 147,
        .name = "tl-client-reader",
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(TypeA).init(&p1, "ddsz/tlclient", "TypeA", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(TypeB).init(&p2, "ddsz/tlclient", "TypeB", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.resolvedTypeCount() >= 1 and p2.resolvedTypeCount() >= 1) break;
    }
    // Each side registered its own minimal and complete object and resolved
    // the peer's minimal type.
    try std.testing.expectEqual(@as(usize, 3), p1.knownTypeCount());
    try std.testing.expectEqual(@as(usize, 3), p2.knownTypeCount());
    try std.testing.expectEqual(@as(u64, 1), p1.resolvedTypeCount());
    try std.testing.expectEqual(@as(u64, 1), p2.resolvedTypeCount());
    // The types are not assignable, so no match is reported.
    try std.testing.expectEqual(@as(usize, 0), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), reader.matchedCount());
}

test "coherent sets are released atomically" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 148,
        .name = "coherent-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 148,
        .name = "coherent-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const presentation = ddsz.dds.qos.Presentation{
        .access_scope = .group,
        .coherent_access = true,
    };
    const writer = try p1.createWriter("ddsz/coherent", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .presentation = presentation,
        },
    });
    const reader = try p2.createReader("ddsz/coherent", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .presentation = presentation,
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // Per-write parameters must survive the coherent-set hold.
    const related = ddsz.SampleIdentity{
        .writer_guid = writer.guid,
        .sequence_number = ddsz.SequenceNumber.fromI64(9),
    };
    try writer.beginCoherentSet();
    try writer.writeWithParams("aaaa", .{ .related_sample_identity = related });
    try writer.write("bbbb");
    try writer.write("cccc");
    // The set is still open: nothing may be visible to the reader yet.
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expect(reader.take(std.testing.allocator) == null);

    try writer.endCoherentSet();
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    const expected = [_][]const u8{ "aaaa", "bbbb", "cccc" };
    for (expected, 0..) |want, i| {
        const sample = reader.take(std.testing.allocator) orelse return error.MissingSample;
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqualStrings(want, sample.payload);
        if (i == 0) {
            try std.testing.expect(sample.related_sample_identity.eql(related));
        } else {
            try std.testing.expect(sample.related_sample_identity.isUnknown());
        }
    }
    try std.testing.expect(reader.take(std.testing.allocator) == null);
}

test "coherent sets wait for reliable repair before release" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 150,
        .name = "coherent-loss-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .drop_every_n = 5,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 150,
        .name = "coherent-loss-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const presentation = ddsz.dds.qos.Presentation{
        .access_scope = .group,
        .coherent_access = true,
    };
    const writer = try p1.createWriter("ddsz/coherent-loss", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 64 },
            .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
            .presentation = presentation,
        },
    });
    const reader = try p2.createReader("ddsz/coherent-loss", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 64 },
            .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
            .presentation = presentation,
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    try writer.beginCoherentSet();
    var bufs: [8][4]u8 = undefined;
    for (&bufs, 0..) |*buf, i| {
        const text = "0000";
        @memcpy(buf, text);
        buf[3] = @intCast('0' + i);
        try writer.write(buf);
    }
    try writer.endCoherentSet();

    // Packets are dropped every third send, so the set only becomes visible
    // after retransmission filled every hole. The first readable sample must
    // come with the whole set, never a prefix of it.
    const deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    var checked = false;
    while (types.monotonicNanos() < deadline and !checked) {
        try p1.step(5);
        try p2.step(5);
        const first = reader.read(std.testing.allocator) orelse continue;
        std.testing.allocator.free(first.payload);
        var visible: usize = 1;
        while (reader.read(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            visible += 1;
        }
        try std.testing.expectEqual(@as(usize, 8), visible);
        checked = true;
    }
    try std.testing.expect(checked);

    var taken: usize = 0;
    while (reader.take(std.testing.allocator)) |sample| {
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqual(@as(u8, '0' + @as(u8, @intCast(taken))), sample.payload[3]);
        taken += 1;
    }
    try std.testing.expectEqual(@as(usize, 8), taken);
}

test "coherent sets do not hold non-coherent readers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 149,
        .name = "coherent-writer-plain-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 149,
        .name = "plain-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/coherent-plain", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .presentation = .{ .access_scope = .group, .coherent_access = true },
        },
    });
    const reader = try p2.createReader("ddsz/coherent-plain", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    try writer.beginCoherentSet();
    try writer.write("xxxx");
    // A reader without coherent access ignores PID_COHERENT_SET.
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const sample = reader.take(std.testing.allocator) orelse return error.MissingSample;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualStrings("xxxx", sample.payload);

    try writer.endCoherentSet();
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    // The end-of-coherent-set marker carries no user data and is not delivered.
    try std.testing.expect(reader.take(std.testing.allocator) == null);
}

test "union and alias typed endpoints exchange data" {
    const Selector = enum(u32) { num, payload, text };
    const Payload = struct { value: u32 };
    const UnionSample = union(Selector) {
        num: u32,
        payload: Payload,
        text: cdr.Str,
    };
    const AliasU32 = ddsz.dds.xtypes.Alias(u32, "oracle::AliasSample");

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 151,
        .name = "union-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 151,
        .name = "union-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const union_qos = ddsz.dds.qos.WriterQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    var writer = try ddsz.TypedWriter(UnionSample).init(&p1, "ddsz/union", "oracle::UnionSample", .{ .qos = union_qos });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(UnionSample).init(&p2, "ddsz/union", "oracle::UnionSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    try writer.write(.{ .num = 42 });
    try writer.write(.{ .payload = .{ .value = 7 } });
    try writer.write(.{ .text = .{ .value = "hello" } });
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    var seen_num = false;
    var seen_payload = false;
    var seen_text = false;
    while (try reader.takeAlloc(std.testing.allocator)) |value| {
        defer ddsz.cdr.freeDecoded(UnionSample, &value, std.testing.allocator);
        switch (value) {
            .num => |n| {
                try std.testing.expectEqual(@as(u32, 42), n);
                seen_num = true;
            },
            .payload => |p| {
                try std.testing.expectEqual(@as(u32, 7), p.value);
                seen_payload = true;
            },
            .text => |t| {
                try std.testing.expectEqualStrings("hello", t.value);
                seen_text = true;
            },
        }
    }
    try std.testing.expect(seen_num and seen_payload and seen_text);

    // The advertised minimal type id is the idlc-compatible union hash.
    const infos = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .writer) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/union")) continue;
        const parsed = ddsz.dds.xtypes.parseTypeInformation(info.type_information).?;
        try std.testing.expectEqualSlices(u8, &.{ 0xcd, 0x48, 0x4a, 0x46, 0xfa, 0x7c, 0xa6, 0xef, 0x75, 0xc1, 0xf7, 0xe0, 0x2c, 0x93 }, &parsed.minimal.hash.bytes);
        found = true;
    }
    try std.testing.expect(found);

    // A root typedef alias round-trips through the typed API too.
    var alias_writer = try ddsz.TypedWriter(AliasU32).init(&p1, "ddsz/alias", "oracle::AliasSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer alias_writer.deinit();
    var alias_reader = try ddsz.TypedReader(AliasU32).init(&p2, "ddsz/alias", "oracle::AliasSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer alias_reader.deinit();
    try pumpUntilMatched(alias_writer.local, alias_reader.local, &p1, &p2, 3000);
    try alias_writer.write(.{ .value = 1234 });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var alias_value: AliasU32 = undefined;
    try std.testing.expect(try alias_reader.take(&alias_value));
    try std.testing.expectEqual(@as(u32, 1234), alias_value.value);
}

test "bitmask typed endpoints exchange data" {
    const Flags = packed struct(u16) {
        read: bool,
        write: bool,
        exec: bool,
        _reserved: u13,
    };
    const BitsSample = struct { flags: Flags };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 152,
        .name = "bitmask-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 152,
        .name = "bitmask-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(BitsSample).init(&p1, "ddsz/bits", "oracle::BitsSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(BitsSample).init(&p2, "ddsz/bits", "oracle::BitsSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    try writer.write(.{ .flags = .{ .read = true, .write = false, .exec = true, ._reserved = 0 } });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    var value: BitsSample = undefined;
    try std.testing.expect(try reader.take(&value));
    try std.testing.expect(value.flags.read);
    try std.testing.expect(!value.flags.write);
    try std.testing.expect(value.flags.exec);

    const infos = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .writer) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/bits")) continue;
        const parsed = ddsz.dds.xtypes.parseTypeInformation(info.type_information).?;
        try std.testing.expectEqualSlices(u8, &.{ 0xcf, 0xb9, 0x04, 0x7f, 0xe0, 0x6a, 0x46, 0xa8, 0xc8, 0x0b, 0x09, 0x25, 0x7b, 0x09 }, &parsed.minimal.hash.bytes);
        found = true;
    }
    try std.testing.expect(found);
}

test "map typed endpoints exchange data" {
    const AttrMap = ddsz.dds.xtypes.Map(ddsz.cdr.Str, u32, 0);
    const MapSample = struct { id: u32, attrs: AttrMap };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 159,
        .name = "map-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 159,
        .name = "map-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(MapSample).init(&p1, "ddsz/map", "oracle::MapSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(MapSample).init(&p2, "ddsz/map", "oracle::MapSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    var entries = [_]AttrMap.Entry{
        .{ .key = .{ .value = "alpha" }, .value = 1 },
        .{ .key = .{ .value = "beta" }, .value = 2 },
    };
    try writer.write(.{ .id = 7, .attrs = .{ .entries = &entries } });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const maybe = try reader.takeAlloc(std.testing.allocator);
    try std.testing.expect(maybe != null);
    var value = maybe.?;
    defer ddsz.cdr.freeDecoded(MapSample, &value, std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 7), value.id);
    try std.testing.expectEqual(@as(usize, 2), value.attrs.entries.len);
    try std.testing.expectEqualStrings("alpha", value.attrs.entries[0].key.value);
    try std.testing.expectEqual(@as(u32, 1), value.attrs.entries[0].value);
    try std.testing.expectEqualStrings("beta", value.attrs.entries[1].key.value);
    try std.testing.expectEqual(@as(u32, 2), value.attrs.entries[1].value);
}

test "appendable typed endpoints exchange data in XCDR1 and XCDR2" {
    const Inner = struct { id: u32, value: u32 };
    const App = ddsz.dds.xtypes.AppendableNamed(Inner, "oracle::AppendableSample");

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 153,
        .name = "appendable-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 153,
        .name = "appendable-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const reps = [_]u16{ 0, 2 };
    for (reps) |representation| {
        var writer = try ddsz.TypedWriter(App).init(&p1, "ddsz/appendable", "oracle::AppendableSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = representation,
            },
        });
        defer writer.deinit();
        var reader = try ddsz.TypedReader(App).init(&p2, "ddsz/appendable", "oracle::AppendableSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = representation,
            },
        });
        defer reader.deinit();
        try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

        try writer.write(.{ .value = .{ .id = 7, .value = 9 } });
        try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
        var value: App = undefined;
        try std.testing.expect(try reader.take(&value));
        try std.testing.expectEqual(@as(u32, 7), value.value.id);
        try std.testing.expectEqual(@as(u32, 9), value.value.value);
    }

    const infos = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .writer) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/appendable")) continue;
        const parsed = ddsz.dds.xtypes.parseTypeInformation(info.type_information).?;
        try std.testing.expectEqualSlices(u8, &.{ 0x98, 0x0f, 0x95, 0x67, 0xb6, 0xbe, 0xfd, 0x38, 0xfc, 0x2c, 0x10, 0x12, 0x7e, 0x42 }, &parsed.minimal.hash.bytes);
        found = true;
    }
    try std.testing.expect(found);
}

test "appendable reader-only members take their IDL default" {
    const WriterInner = struct { first: i32 };
    const WriterType = ddsz.AppendableNamed(WriterInner, "ddsz::EvolvedDefaults");
    const ReaderInner = struct {
        first: i32,
        second: i32 = 9,

        pub fn xtypesDefaultValue() @This() {
            return .{ .first = 0, .second = 9 };
        }
        pub const xtypes_member_defaults = .{ .second = @as(i32, 9) };
    };
    const ReaderType = ddsz.AppendableNamed(ReaderInner, "ddsz::EvolvedDefaults");

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 156,
        .name = "evolved-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 156,
        .name = "evolved-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(WriterType).init(&p1, "ddsz/evolved", "ddsz::EvolvedDefaults", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .data_representation = 2,
        },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(ReaderType).init(&p2, "ddsz/evolved", "ddsz::EvolvedDefaults", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .data_representation = 2,
        },
    });
    defer reader.deinit();
    // The reader adds a required member that the writer does not have; the
    // endpoints still match (CycloneDDS 0.10.5 accepts the same evolution).
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    try writer.write(.{ .value = .{ .first = 42 } });
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var value: ReaderType = undefined;
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(i32, 42), value.value.first);
    try std.testing.expectEqual(@as(i32, 9), value.value.second);
}

test "mutable typed endpoints exchange data in XCDR1 and XCDR2" {
    const Inner = struct { id: u32, value: u32 };
    const Mut = ddsz.dds.xtypes.MutableNamed(Inner, "oracle::MutableSample");

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 154,
        .name = "mutable-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 154,
        .name = "mutable-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const reps = [_]u16{ 0, 2 };
    for (reps) |representation| {
        var writer = try ddsz.TypedWriter(Mut).init(&p1, "ddsz/mutable", "oracle::MutableSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = representation,
            },
        });
        defer writer.deinit();
        var reader = try ddsz.TypedReader(Mut).init(&p2, "ddsz/mutable", "oracle::MutableSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = representation,
            },
        });
        defer reader.deinit();
        try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

        try writer.write(.{ .value = .{ .id = 7, .value = 9 } });
        try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
        var value: Mut = undefined;
        try std.testing.expect(try reader.take(&value));
        try std.testing.expectEqual(@as(u32, 7), value.value.id);
        try std.testing.expectEqual(@as(u32, 9), value.value.value);
    }

    const infos = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .writer) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/mutable")) continue;
        const parsed = ddsz.dds.xtypes.parseTypeInformation(info.type_information).?;
        try std.testing.expectEqualSlices(u8, &.{ 0x35, 0xc4, 0xff, 0xed, 0x4d, 0x8d, 0xac, 0x28, 0x60, 0x64, 0x36, 0x8a, 0x01, 0x1b }, &parsed.minimal.hash.bytes);
        found = true;
    }
    try std.testing.expect(found);
}

test "optional members round-trip through typed endpoints" {
    const Sample = struct { maybe: ?u32, always: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 155,
        .name = "optional-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 155,
        .name = "optional-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(Sample).init(&p1, "ddsz/optional", "oracle::OptionalSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .data_representation = 2,
        },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(Sample).init(&p2, "ddsz/optional", "oracle::OptionalSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .data_representation = 2,
        },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    try writer.write(.{ .maybe = 42, .always = 7 });
    try writer.write(.{ .maybe = null, .always = 8 });
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var value: Sample = undefined;
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(?u32, 42), value.maybe);
    try std.testing.expectEqual(@as(u32, 7), value.always);
    try std.testing.expect(try reader.take(&value));
    try std.testing.expectEqual(@as(?u32, null), value.maybe);
    try std.testing.expectEqual(@as(u32, 8), value.always);

    const infos = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .writer) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/optional")) continue;
        const parsed = ddsz.dds.xtypes.parseTypeInformation(info.type_information).?;
        try std.testing.expectEqualSlices(u8, &.{ 0xdf, 0x43, 0xa6, 0xa9, 0x64, 0xc5, 0x23, 0x32, 0x5a, 0x4a, 0x99, 0x6a, 0x55, 0x27 }, &parsed.minimal.hash.bytes);
        found = true;
    }
    try std.testing.expect(found);
}

test "IPv6 user data locators and delivery" {
    const loopback6 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 156,
        .name = "ipv6-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .interface_ip_v6 = loopback6,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 156,
        .name = "ipv6-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .interface_ip_v6 = loopback6,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    // SPDP must advertise the IPv6 metatraffic locator, and discovery must
    // have parsed it for both peers.
    const peer_seen_by_p1 = p1.findParticipant(p2.guid_prefix) orelse return error.DiscoveryTimeout;
    const peer_seen_by_p2 = p2.findParticipant(p1.guid_prefix) orelse return error.DiscoveryTimeout;
    try std.testing.expect(peer_seen_by_p1.metatraffic_unicast_v6 != null);
    try std.testing.expect(peer_seen_by_p2.metatraffic_unicast_v6 != null);
    try std.testing.expectEqual(ddsz.rtps.types.Locator.kind_udp_v6, peer_seen_by_p1.metatraffic_unicast_v6.?.kind);

    const writer = try p1.createWriter("ddsz/ipv6", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    const reader = try p2.createReader("ddsz/ipv6", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // Both sides must have selected the kind-2 (UDPv6) locator.
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.matched.items.len);
    try std.testing.expectEqual(ddsz.rtps.types.Locator.kind_udp_v6, writer.matched.items[0].locator.?.kind);
    try std.testing.expectEqual(ddsz.rtps.types.Locator.kind_udp_v6, reader.matched.items[0].locator.?.kind);

    try writer.writeBatch(&.{ "aaaa", "bbbb", "cccc" });
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    const expected = [_][]const u8{ "aaaa", "bbbb", "cccc" };
    for (expected) |want| {
        const sample = reader.take(std.testing.allocator) orelse return error.MissingSample;
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqualStrings(want, sample.payload);
    }

    // The remote endpoint snapshots advertise the IPv6 locator too.
    const infos = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .writer) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/ipv6")) continue;
        try std.testing.expectEqual(ddsz.rtps.types.Locator.kind_udp_v6, info.unicast_v6.?.kind);
        try std.testing.expectEqualSlices(u8, &loopback6, &info.unicast_v6.?.address);
        found = true;
    }
    try std.testing.expect(found);
}

/// Find the first non-loopback IPv6 address in /proc/net/if_inet6. The
/// returned interface is assumed to be multicast-capable (Linux sets the
/// MULTICAST flag on Ethernet interfaces).
fn findMulticastIp6() ?[16]u8 {
    const linux = std.os.linux;
    const fd_rc = linux.open("/proc/net/if_inet6", .{ .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var buf: [8192]u8 = undefined;
    const read_rc = linux.read(fd, &buf, buf.len);
    if (linux.errno(read_rc) != .SUCCESS) return null;
    const len: usize = @intCast(read_rc);
    var lines = std.mem.splitScalar(u8, buf[0..len], '\n');
    while (lines.next()) |line| {
        if (line.len < 35) continue;
        const ifindex = std.fmt.parseInt(u32, line[33..35], 16) catch continue;
        if (ifindex == 1) continue; // loopback
        var addr: [16]u8 = undefined;
        var valid = true;
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            addr[i] = std.fmt.parseInt(u8, line[i * 2 ..][0..2], 16) catch {
                valid = false;
                break;
            };
        }
        if (!valid) continue;
        // Only return an interface on which an IPv6 multicast join succeeds.
        var probe = ddsz.transport.Socket.open(
            .{ .family = .v6, .ip6 = [_]u8{0} ** 16, .port = 0 },
            .{
                .family = .v6,
                .multicast_group_v6 = ddsz.transport.DEFAULT_MULTICAST_GROUP_V6,
                .interface_index = ifindex,
            },
        ) catch continue;
        probe.close();
        return addr;
    }
    return null;
}

test "IPv6 multicast SPDP discovers peers without IPv4 multicast" {
    const addr = findMulticastIp6() orelse return error.SkipZigTest;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 157,
        .name = "ipv6-mc-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .multicast = false,
        .multicast_v6 = true,
        .interface_ip_v6 = addr,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 157,
        .name = "ipv6-mc-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .multicast = false,
        .multicast_v6 = true,
        .interface_ip_v6 = addr,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 5000);

    const peer = p1.findParticipant(p2.guid_prefix) orelse return error.DiscoveryTimeout;
    try std.testing.expect(peer.metatraffic_unicast_v6 != null);
    try std.testing.expect(peer.metatraffic_multicast_v6 != null);
    try std.testing.expectEqual(ddsz.rtps.types.Locator.kind_udp_v6, peer.metatraffic_multicast_v6.?.kind);

    const writer = try p1.createWriter("ddsz/ipv6mc", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    const reader = try p2.createReader("ddsz/ipv6mc", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);
    try std.testing.expectEqual(ddsz.rtps.types.Locator.kind_udp_v6, writer.matched.items[0].locator.?.kind);

    try writer.writeBatch(&.{"v6mc"});
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    const sample = reader.take(std.testing.allocator) orelse return error.MissingSample;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualStrings("v6mc", sample.payload);
}

test "ordered access delivers reliable samples in sequence order" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 157,
        .name = "ordered-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .drop_every_n = 5,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 157,
        .name = "ordered-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const presentation = ddsz.dds.qos.Presentation{
        .access_scope = .instance,
        .ordered_access = true,
    };
    const writer = try p1.createWriter("ddsz/ordered", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 64 },
            .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
            .presentation = presentation,
        },
    });
    const reader = try p2.createReader("ddsz/ordered", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 64 },
            .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
            .presentation = presentation,
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const total: u32 = 20;
    var bufs: [total][4]u8 = undefined;
    var payloads: [total][]const u8 = undefined;
    for (&bufs, 0..) |*buf, i| {
        std.mem.writeInt(u32, buf, @intCast(i), .little);
        payloads[i] = buf;
    }
    for (payloads) |payload| try writer.write(payload);

    var last_sn: i64 = 0;
    var count: u32 = 0;
    const deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count < total) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            defer std.testing.allocator.free(sample.payload);
            const sn = sample.sn.toI64();
            try std.testing.expect(sn > last_sn);
            last_sn = sn;
            count += 1;
        }
    }
    try std.testing.expectEqual(total, count);
}

test "ordered access skips best-effort gaps and keeps received order" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 158,
        .name = "ordered-be-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .drop_every_n = 3,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 158,
        .name = "ordered-be-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const presentation = ddsz.dds.qos.Presentation{
        .access_scope = .instance,
        .ordered_access = true,
    };
    const writer = try p1.createWriter("ddsz/ordered-be", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .presentation = presentation,
        },
    });
    const reader = try p2.createReader("ddsz/ordered-be", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .presentation = presentation,
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const total: u32 = 20;
    var bufs: [total][4]u8 = undefined;
    var payloads: [total][]const u8 = undefined;
    for (&bufs, 0..) |*buf, i| {
        std.mem.writeInt(u32, buf, @intCast(i), .little);
        payloads[i] = buf;
    }
    for (payloads) |payload| try writer.write(payload);

    var last_sn: i64 = 0;
    var count: u32 = 0;
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            defer std.testing.allocator.free(sample.payload);
            const sn = sample.sn.toI64();
            try std.testing.expect(sn > last_sn);
            last_sn = sn;
            count += 1;
        }
    }
    try std.testing.expect(count > 0);
    try std.testing.expect(count < total);
}

const sec_test_ca = @embedFile("testdata/test_ca.der");
const sec_test_leaf_a = @embedFile("testdata/test_rsa_leaf.der");
const sec_test_key_a = @embedFile("testdata/test_rsa_leaf.key.der");
const sec_test_leaf_b = @embedFile("testdata/test_rsa_leaf2.der");
const sec_test_key_b = @embedFile("testdata/test_rsa_leaf2.key.der");
/// Signed permissions documents that restrict ddsz/tagged/* to the
/// classification=secret data tag.
const sec_tags_permissions_a = @embedFile("testdata/test_permissions_tags_a.p7s");
const sec_tags_permissions_b = @embedFile("testdata/test_permissions_tags_b.p7s");

test "security: participants authenticate over UDP" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 210,
        .name = "sec-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 210,
        .name = "sec-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_b,
            .private_key_der = sec_test_key_b,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
        },
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);

    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.isAuthenticated(p2.guid_prefix) and p2.isAuthenticated(p1.guid_prefix)) break;
    }

    // Security participants use certificate-adjusted GUID prefixes.
    try std.testing.expect((p1.guid_prefix.bytes[0] & 0x80) != 0);
    try std.testing.expect((p2.guid_prefix.bytes[0] & 0x80) != 0);
    try std.testing.expect(p1.isAuthenticated(p2.guid_prefix));
    try std.testing.expect(p2.isAuthenticated(p1.guid_prefix));
    const secret_a = p1.sharedSecret(p2.guid_prefix).?;
    const secret_b = p2.sharedSecret(p1.guid_prefix).?;
    try std.testing.expectEqualSlices(u8, &secret_a, &secret_b);
    try std.testing.expect(!std.mem.eql(u8, &secret_a, &[_]u8{0} ** 32));
}

test "security: participant without identity does not authenticate" {
    var secured = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 211,
        .name = "sec-only",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
        },
    });
    defer secured.deinit();
    var plain = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 211,
        .name = "plain",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer plain.deinit();

    try pumpUntilDiscovered(&secured, &plain, 3000);
    try pump(&secured, &plain, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(!secured.isAuthenticated(plain.guid_prefix));
    try std.testing.expect(secured.sharedSecret(plain.guid_prefix) == null);
}

test "security: builtin secure SPDP endpoints exchange participant data" {
    const governance =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<dds>
        \\  <domain_access_rules>
        \\    <domain_rule>
        \\      <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\      <allow_unauthenticated_participants>false</allow_unauthenticated_participants>
        \\      <enable_join_access_control>true</enable_join_access_control>
        \\      <discovery_protection_kind>ENCRYPT</discovery_protection_kind>
        \\      <liveliness_protection_kind>NONE</liveliness_protection_kind>
        \\      <rtps_protection_kind>NONE</rtps_protection_kind>
        \\    </domain_rule>
        \\  </domain_access_rules>
        \\</dds>
    ;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 213,
        .name = "sec-spdp-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 213,
        .name = "sec-spdp-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_b,
            .private_key_der = sec_test_key_b,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p2.deinit();

    try std.testing.expect(p1.secureSpdpEnabled());
    try std.testing.expect(p2.secureSpdpEnabled());

    try pumpUntilDiscovered(&p1, &p2, 3000);
    const auth_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < auth_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.isAuthenticated(p2.guid_prefix) and p2.isAuthenticated(p1.guid_prefix)) break;
    }
    try std.testing.expect(p1.isAuthenticated(p2.guid_prefix));
    try std.testing.expect(p2.isAuthenticated(p1.guid_prefix));

    // Secure participant data is only sent after authentication and token
    // exchange; wait for at least one secure SPDP sample in both directions.
    const spdp_deadline = types.monotonicNanos() + 6 * std.time.ns_per_s;
    while (types.monotonicNanos() < spdp_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.spdpSecureCounts().rx > 0 and p2.spdpSecureCounts().rx > 0) break;
    }
    const counts_a = p1.spdpSecureCounts();
    const counts_b = p2.spdpSecureCounts();
    try std.testing.expect(counts_a.tx > 0);
    try std.testing.expect(counts_b.tx > 0);
    try std.testing.expect(counts_a.rx > 0);
    try std.testing.expect(counts_b.rx > 0);
}

test "security: protected SEDP discovery carries endpoint announcements" {
    const governance =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<dds>
        \\  <domain_access_rules>
        \\    <domain_rule>
        \\      <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\      <allow_unauthenticated_participants>false</allow_unauthenticated_participants>
        \\      <enable_join_access_control>true</enable_join_access_control>
        \\      <discovery_protection_kind>ENCRYPT</discovery_protection_kind>
        \\      <liveliness_protection_kind>NONE</liveliness_protection_kind>
        \\      <rtps_protection_kind>NONE</rtps_protection_kind>
        \\      <topic_access_rules>
        \\        <topic_rule>
        \\          <topic_expression>*</topic_expression>
        \\          <enable_discovery_protection>true</enable_discovery_protection>
        \\          <enable_liveliness_protection>false</enable_liveliness_protection>
        \\          <enable_read_access_control>false</enable_read_access_control>
        \\          <enable_write_access_control>false</enable_write_access_control>
        \\          <metadata_protection_kind>NONE</metadata_protection_kind>
        \\          <data_protection_kind>NONE</data_protection_kind>
        \\        </topic_rule>
        \\      </topic_access_rules>
        \\    </domain_rule>
        \\  </domain_access_rules>
        \\</dds>
    ;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 214,
        .name = "sec-sedp-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 214,
        .name = "sec-sedp-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_b,
            .private_key_der = sec_test_key_b,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    const auth_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < auth_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.isAuthenticated(p2.guid_prefix) and p2.isAuthenticated(p1.guid_prefix)) break;
    }
    try std.testing.expect(p1.isAuthenticated(p2.guid_prefix));
    try std.testing.expect(p2.isAuthenticated(p1.guid_prefix));

    const writer = try p1.createWriter("ddsz/secure-discovery", "TestSample", .{});
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/secure-discovery", "TestSample", .{});
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    const counts_a = p1.sedpSecureCounts();
    const counts_b = p2.sedpSecureCounts();
    try std.testing.expect(counts_a.tx > 0);
    try std.testing.expect(counts_b.rx > 0);

    // The endpoint match created by protected discovery carries data.
    const payload = try makePayload(std.testing.allocator, 0x5ec0de);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const data_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < data_deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x5ec0de), try decodePayload(std.testing.allocator, received.?.payload));
}

test "security: application-thread receive handles encrypted user data" {
    const governance =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<dds>
        \\  <domain_access_rules>
        \\    <domain_rule>
        \\      <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\      <allow_unauthenticated_participants>false</allow_unauthenticated_participants>
        \\      <enable_join_access_control>true</enable_join_access_control>
        \\      <discovery_protection_kind>NONE</discovery_protection_kind>
        \\      <liveliness_protection_kind>NONE</liveliness_protection_kind>
        \\      <rtps_protection_kind>NONE</rtps_protection_kind>
        \\      <topic_access_rules>
        \\        <topic_rule>
        \\          <topic_expression>*</topic_expression>
        \\          <enable_discovery_protection>false</enable_discovery_protection>
        \\          <enable_liveliness_protection>false</enable_liveliness_protection>
        \\          <enable_read_access_control>false</enable_read_access_control>
        \\          <enable_write_access_control>false</enable_write_access_control>
        \\          <metadata_protection_kind>NONE</metadata_protection_kind>
        \\          <data_protection_kind>ENCRYPT</data_protection_kind>
        \\        </topic_rule>
        \\      </topic_access_rules>
        \\    </domain_rule>
        \\  </domain_access_rules>
        \\</dds>
    ;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 218,
        .name = "sec-app-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 218,
        .name = "sec-app-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_b,
            .private_key_der = sec_test_key_b,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);
    const auth_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < auth_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.isAuthenticated(p2.guid_prefix) and p2.isAuthenticated(p1.guid_prefix)) break;
    }
    try std.testing.expect(p1.isAuthenticated(p2.guid_prefix));
    try std.testing.expect(p2.isAuthenticated(p1.guid_prefix));

    const writer = try p1.createWriter("ddsz/secure-app", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/secure-app", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);
    // Crypto tokens are flushed on a 200 ms cadence; wait for the payload key
    // before the reader loses its reactor, otherwise the ciphertext would be
    // all that is left to deliver.
    const key_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < key_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p2.remote_writer_keys.get(writer.guid)) |keys| {
            if (keys.payload != null) break;
        }
    }
    try std.testing.expect(p2.remote_writer_keys.get(writer.guid) != null);
    try std.testing.expect(p2.remote_writer_keys.get(writer.guid).?.payload != null);

    // From here the application thread is the only receiver.
    p2.stop();
    defer p2.start() catch {};

    const payload = try makePayload(std.testing.allocator, 0x5ec0de);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        received = reader.take(std.testing.allocator);
        if (received == null) std.atomic.spinLoopHint();
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x5ec0de), try decodePayload(std.testing.allocator, received.?.payload));
    try std.testing.expect(p2.appPolledDatagrams() > 0);
}

test "security: encrypted payload without keys is dropped, never delivered as ciphertext" {
    const governance =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<dds>
        \\  <domain_access_rules>
        \\    <domain_rule>
        \\      <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\      <allow_unauthenticated_participants>false</allow_unauthenticated_participants>
        \\      <enable_join_access_control>true</enable_join_access_control>
        \\      <discovery_protection_kind>NONE</discovery_protection_kind>
        \\      <liveliness_protection_kind>NONE</liveliness_protection_kind>
        \\      <rtps_protection_kind>NONE</rtps_protection_kind>
        \\      <topic_access_rules>
        \\        <topic_rule>
        \\          <topic_expression>*</topic_expression>
        \\          <enable_discovery_protection>false</enable_discovery_protection>
        \\          <enable_liveliness_protection>false</enable_liveliness_protection>
        \\          <enable_read_access_control>false</enable_read_access_control>
        \\          <enable_write_access_control>false</enable_write_access_control>
        \\          <metadata_protection_kind>NONE</metadata_protection_kind>
        \\          <data_protection_kind>ENCRYPT</data_protection_kind>
        \\        </topic_rule>
        \\      </topic_access_rules>
        \\    </domain_rule>
        \\  </domain_access_rules>
        \\</dds>
    ;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 219,
        .name = "sec-nokey-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 219,
        .name = "sec-nokey-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_b,
            .private_key_der = sec_test_key_b,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);
    const auth_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < auth_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.isAuthenticated(p2.guid_prefix) and p2.isAuthenticated(p1.guid_prefix)) break;
    }
    const writer = try p1.createWriter("ddsz/secure-nokey", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/secure-nokey", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    // Stop the reader before the 200 ms token flush installs payload keys.
    p2.stop();
    defer p2.start() catch {};
    try std.testing.expect(p2.remote_writer_keys.get(writer.guid) == null);

    const payload = try makePayload(std.testing.allocator, 0x5ec0de);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 300 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        if (reader.take(std.testing.allocator)) |sample| {
            std.testing.allocator.free(sample.payload);
            return error.CiphertextDeliveredAsSample;
        }
        std.atomic.spinLoopHint();
    }
    try std.testing.expect(p2.appPolledDatagrams() > 0);
}

fn allowUnauthenticatedGovernance(comptime allow: bool) []const u8 {
    if (allow) {
        return
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<dds><domain_access_rules><domain_rule>
        \\  <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\  <allow_unauthenticated_participants>true</allow_unauthenticated_participants>
        \\  <enable_join_access_control>false</enable_join_access_control>
        \\  <discovery_protection_kind>NONE</discovery_protection_kind>
        \\  <liveliness_protection_kind>NONE</liveliness_protection_kind>
        \\  <rtps_protection_kind>NONE</rtps_protection_kind>
        \\  <topic_access_rules><topic_rule>
        \\    <topic_expression>*</topic_expression>
        \\    <enable_discovery_protection>false</enable_discovery_protection>
        \\    <enable_liveliness_protection>false</enable_liveliness_protection>
        \\    <enable_read_access_control>false</enable_read_access_control>
        \\    <enable_write_access_control>false</enable_write_access_control>
        \\    <metadata_protection_kind>NONE</metadata_protection_kind>
        \\    <data_protection_kind>NONE</data_protection_kind>
        \\  </topic_rule></topic_access_rules>
        \\</domain_rule></domain_access_rules></dds>
        ;
    }
    return
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<dds><domain_access_rules><domain_rule>
    \\  <domains><id_range><min>0</min><max>230</max></id_range></domains>
    \\  <allow_unauthenticated_participants>false</allow_unauthenticated_participants>
    \\  <enable_join_access_control>false</enable_join_access_control>
    \\  <discovery_protection_kind>NONE</discovery_protection_kind>
    \\  <liveliness_protection_kind>NONE</liveliness_protection_kind>
    \\  <rtps_protection_kind>NONE</rtps_protection_kind>
    \\  <topic_access_rules><topic_rule>
    \\    <topic_expression>*</topic_expression>
    \\    <enable_discovery_protection>false</enable_discovery_protection>
    \\    <enable_liveliness_protection>false</enable_liveliness_protection>
    \\    <enable_read_access_control>false</enable_read_access_control>
    \\    <enable_write_access_control>false</enable_write_access_control>
    \\    <metadata_protection_kind>NONE</metadata_protection_kind>
    \\    <data_protection_kind>NONE</data_protection_kind>
    \\  </topic_rule></topic_access_rules>
    \\</domain_rule></domain_access_rules></dds>
    ;
}

test "security: allow_unauthenticated_participants gates plain peers" {
    var secured = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 215,
        .name = "sec-allow-plain",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = allowUnauthenticatedGovernance(true),
        },
    });
    defer secured.deinit();
    var plain = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 215,
        .name = "plain-allowed",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer plain.deinit();

    try pumpUntilDiscovered(&secured, &plain, 3000);
    const writer = try secured.createWriter("ddsz/plain", "TestSample", .{});
    defer secured.destroyWriter(writer);
    const reader = try plain.createReader("ddsz/plain", "TestSample", .{});
    defer plain.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &secured, &plain, 5000);

    const payload = try makePayload(std.testing.allocator, 0xa11a);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try secured.step(5);
        try plain.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0xa11a), try decodePayload(std.testing.allocator, received.?.payload));
}

test "security: unauthenticated peers are denied by default" {
    var secured = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 216,
        .name = "sec-deny-plain",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = allowUnauthenticatedGovernance(false),
        },
    });
    defer secured.deinit();
    var plain = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 216,
        .name = "plain-denied",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer plain.deinit();

    try pumpUntilDiscovered(&secured, &plain, 3000);
    const writer = try secured.createWriter("ddsz/plain", "TestSample", .{});
    defer secured.destroyWriter(writer);
    const reader = try plain.createReader("ddsz/plain", "TestSample", .{});
    defer plain.destroyReader(reader);
    try pump(&secured, &plain, types.monotonicNanos() + 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 0), writer.matched.items.len);
}

test "security: origin-authenticated metadata protection" {
    const governance =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<dds><domain_access_rules><domain_rule>
        \\  <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\  <allow_unauthenticated_participants>false</allow_unauthenticated_participants>
        \\  <enable_join_access_control>false</enable_join_access_control>
        \\  <discovery_protection_kind>NONE</discovery_protection_kind>
        \\  <liveliness_protection_kind>NONE</liveliness_protection_kind>
        \\  <rtps_protection_kind>NONE</rtps_protection_kind>
        \\  <topic_access_rules><topic_rule>
        \\    <topic_expression>*</topic_expression>
        \\    <enable_discovery_protection>false</enable_discovery_protection>
        \\    <enable_liveliness_protection>false</enable_liveliness_protection>
        \\    <enable_read_access_control>false</enable_read_access_control>
        \\    <enable_write_access_control>false</enable_write_access_control>
        \\    <metadata_protection_kind>SIGN_WITH_ORIGIN_AUTHENTICATION</metadata_protection_kind>
        \\    <data_protection_kind>NONE</data_protection_kind>
        \\  </topic_rule></topic_access_rules>
        \\</domain_rule></domain_access_rules></dds>
    ;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 217,
        .name = "origin-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 217,
        .name = "origin-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_b,
            .private_key_der = sec_test_key_b,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    const auth_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < auth_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.isAuthenticated(p2.guid_prefix) and p2.isAuthenticated(p1.guid_prefix)) break;
    }
    try std.testing.expect(p1.isAuthenticated(p2.guid_prefix));

    const writer = try p1.createWriter("ddsz/origin", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/origin", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    // Allow the writer token with receiver-specific material to arrive.
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    const payload = try makePayload(std.testing.allocator, 0x0a11a);
    defer std.testing.allocator.free(payload);
    const deadline = types.monotonicNanos() + 4 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try writer.write(payload);
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x0a11a), try decodePayload(std.testing.allocator, received.?.payload));
}

test "security: origin-authenticated discovery protection" {
    const governance =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<dds><domain_access_rules><domain_rule>
        \\  <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\  <allow_unauthenticated_participants>false</allow_unauthenticated_participants>
        \\  <enable_join_access_control>false</enable_join_access_control>
        \\  <discovery_protection_kind>SIGN_WITH_ORIGIN_AUTHENTICATION</discovery_protection_kind>
        \\  <liveliness_protection_kind>NONE</liveliness_protection_kind>
        \\  <rtps_protection_kind>NONE</rtps_protection_kind>
        \\  <topic_access_rules><topic_rule>
        \\    <topic_expression>*</topic_expression>
        \\    <enable_discovery_protection>true</enable_discovery_protection>
        \\    <enable_liveliness_protection>false</enable_liveliness_protection>
        \\    <enable_read_access_control>false</enable_read_access_control>
        \\    <enable_write_access_control>false</enable_write_access_control>
        \\    <metadata_protection_kind>NONE</metadata_protection_kind>
        \\    <data_protection_kind>NONE</data_protection_kind>
        \\  </topic_rule></topic_access_rules>
        \\</domain_rule></domain_access_rules></dds>
    ;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 218,
        .name = "origin-disc-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 218,
        .name = "origin-disc-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_b,
            .private_key_der = sec_test_key_b,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
        },
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    const auth_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < auth_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.isAuthenticated(p2.guid_prefix) and p2.isAuthenticated(p1.guid_prefix)) break;
    }
    try std.testing.expect(p1.isAuthenticated(p2.guid_prefix));

    const writer = try p1.createWriter("ddsz/origin-disc", "TestSample", .{});
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/origin-disc", "TestSample", .{});
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);

    const payload = try makePayload(std.testing.allocator, 0xd15c);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0xd15c), try decodePayload(std.testing.allocator, received.?.payload));
}

test "TCP-only participants discover and exchange reliable data" {
    // Server: TCP listener on an ephemeral port, no UDP sockets at all.
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 210,
        .name = "tcp-server",
        .interface_ip = .{ 127, 0, 0, 1 },
        .tcp_port = 0,
        .tcp_only = true,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    try std.testing.expect(p1.meta_uc.fd == -1);
    try std.testing.expect(p1.user_uc.fd == -1);
    const server_port = p1.tcp.?.listen_port;
    try std.testing.expect(server_port != 0);

    // Client: TCP-only with a unicast bootstrap peer.
    const peers = [_]ddsz.transport.Address{
        ddsz.transport.Address.tcpV4(.{ 127, 0, 0, 1 }, server_port),
    };
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 210,
        .name = "tcp-client",
        .interface_ip = .{ 127, 0, 0, 1 },
        .tcp_port = 0,
        .tcp_only = true,
        .initial_peers = &peers,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 5000);
    try std.testing.expect(p1.tcp.?.liveConnectionCount() > 0);
    try std.testing.expect(p2.tcp.?.liveConnectionCount() > 0);

    const writer = try p1.createWriter("ddsz/tcp", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 32 } },
    });
    const reader = try p2.createReader("ddsz/tcp", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 32 } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    const total: u32 = 20;
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }

    var seen = [_]bool{false} ** 20;
    var count: usize = 0;
    const deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count < total) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            const value = try decodePayload(std.testing.allocator, sample.payload);
            std.testing.allocator.free(sample.payload);
            if (value < total and !seen[value]) {
                seen[value] = true;
                count += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, total), count);
    for (seen) |present| try std.testing.expect(present);
}

test "TLS 1.3 protects RTPS over TCP" {
    const chains_a = [_][]const u8{sec_test_leaf_a};
    const chains_b = [_][]const u8{sec_test_leaf_b};

    // Server: TCP-only participant with mutual-TLS protection.
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 214,
        .name = "tls-tcp-server",
        .interface_ip = .{ 127, 0, 0, 1 },
        .tcp_port = 0,
        .tcp_only = true,
        .tcp_tls = .{
            .certificate_chain = &chains_a,
            .private_key_der = sec_test_key_a,
            .trusted_ca_der = sec_test_ca,
        },
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    try std.testing.expect(p1.meta_uc.fd == -1);
    try std.testing.expect(p1.user_uc.fd == -1);
    const server_port = p1.tcp.?.listen_port;
    try std.testing.expect(server_port != 0);

    const peers = [_]ddsz.transport.Address{
        ddsz.transport.Address.tcpV4(.{ 127, 0, 0, 1 }, server_port),
    };
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 214,
        .name = "tls-tcp-client",
        .interface_ip = .{ 127, 0, 0, 1 },
        .tcp_port = 0,
        .tcp_only = true,
        .tcp_tls = .{
            .certificate_chain = &chains_b,
            .private_key_der = sec_test_key_b,
            .trusted_ca_der = sec_test_ca,
        },
        .initial_peers = &peers,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 5000);
    try std.testing.expect(p1.tcp.?.liveConnectionCount() > 0);
    try std.testing.expect(p2.tcp.?.liveConnectionCount() > 0);

    const writer = try p1.createWriter("ddsz/tls-tcp", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 32 } },
    });
    const reader = try p2.createReader("ddsz/tls-tcp", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 32 } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    const total: u32 = 10;
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        const payload = try makePayload(std.testing.allocator, i);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }

    var seen = [_]bool{false} ** 10;
    var count: usize = 0;
    const deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and count < total) {
        try p1.step(5);
        try p2.step(5);
        while (reader.take(std.testing.allocator)) |sample| {
            const value = try decodePayload(std.testing.allocator, sample.payload);
            std.testing.allocator.free(sample.payload);
            if (value < total and !seen[value]) {
                seen[value] = true;
                count += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, total), count);
}

test "multicast-less UDP participants discover through initial peers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 213,
        .name = "unicast-a",
        .interface_ip = .{ 127, 0, 0, 1 },
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    try std.testing.expect(p1.meta_mc.fd == -1);
    try std.testing.expect(p1.user_mc.fd == -1);

    const peers = [_]ddsz.transport.Address{
        ddsz.transport.Address.v4(.{ 127, 0, 0, 1 }, p1.ports.unicast_metatraffic),
    };
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 213,
        .name = "unicast-b",
        .interface_ip = .{ 127, 0, 0, 1 },
        .multicast = false,
        .initial_peers = &peers,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 5000);

    const writer = try p1.createWriter("ddsz/unicast", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    const reader = try p2.createReader("ddsz/unicast", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    const payload = try makePayload(std.testing.allocator, 0x5eed);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x5eed), try decodePayload(std.testing.allocator, received.?.payload));
}

test "domain tags gate participant discovery and matching" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 220,
        .name = "tag-alpha-a",
        .domain_tag = "alpha",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 220,
        .name = "tag-beta",
        .domain_tag = "beta",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pump(&p1, &p2, types.monotonicNanos() + 800 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), p1.participantCount());
    try std.testing.expectEqual(@as(usize, 0), p2.participantCount());

    var p3 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 220,
        .name = "tag-alpha-b",
        .domain_tag = "alpha",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p3.deinit();
    try pumpUntilDiscovered(&p1, &p3, 3000);
    try std.testing.expectEqual(@as(usize, 1), p1.participantCount());
    try std.testing.expectEqual(@as(usize, 1), p3.participantCount());

    // The empty tag is a value, not a wildcard: an untagged participant must
    // not join tagged ones.
    var p4 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 220,
        .name = "tag-empty",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p4.deinit();
    try pump(&p1, &p4, types.monotonicNanos() + 600 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), p4.participantCount());
    try std.testing.expectEqual(@as(usize, 1), p1.participantCount());

    const writer = try p1.createWriter("ddsz/tagged", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p3.createReader("ddsz/tagged", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p3, 3000);

    const payload = try makePayload(std.testing.allocator, 0x7a9);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p3.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x7a9), try decodePayload(std.testing.allocator, received.?.payload));
}

test "unrecognized incompatible PIDs reject participants and endpoints" {
    const allocator = std.testing.allocator;
    var p = try ddsz.Participant.init(allocator, .{
        .domain_id = 221,
        .name = "incompat-target",
        .interface_ip = .{ 127, 0, 0, 1 },
        .multicast = false,
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();

    const prefix = types.GuidPrefix{ .bytes = .{ 0xde, 0xad, 0xbe, 0xef, 1, 2, 3, 4, 5, 6, 7, 8 } };
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    _ = try cdr.beginEncapsulated(allocator, &payload, .pl_cdr_le);
    var pb = ddsz.rtps.parameter.Builder.init(allocator, &payload, .little);
    try pb.addRaw(ddsz.rtps.parameter.PID_PROTOCOL_VERSION, &.{ 2, 5, 0, 0 });
    try pb.addRaw(ddsz.rtps.parameter.PID_VENDOR_ID, &.{ 0x5a, 0x5a, 0, 0 });
    try pb.addGuid(ddsz.rtps.parameter.PID_PARTICIPANT_GUID, ddsz.Guid.init(prefix, ddsz.EntityId.participant));
    try pb.addDuration(ddsz.rtps.parameter.PID_PARTICIPANT_LEASE_DURATION, types.Duration.fromMillis(3000));
    try pb.addU32(ddsz.rtps.parameter.PID_PARTICIPANT_BUILTIN_ENDPOINTS, ddsz.rtps.parameter.DEFAULT_BUILTIN_ENDPOINTS);
    try pb.addRaw(0x4015, &.{ 0, 0, 0, 0 });
    try pb.addSentinel();

    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(allocator);
    var builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, prefix, .little);
    try builder.addData(
        ddsz.EntityId.unknown,
        ddsz.EntityId.spdp_writer,
        ddsz.SequenceNumber.fromI64(1),
        null,
        payload.items,
        true,
    );
    try sock.sendTo(.{ .ip = p.local_ip, .port = p.ports.unicast_metatraffic }, packet.items);
    try pumpOne(&p, 300);
    try std.testing.expectEqual(@as(usize, 0), p.participantCount());

    // A compatible SPDP from the same prefix clears the incompatible state.
    payload.clearRetainingCapacity();
    _ = try cdr.beginEncapsulated(allocator, &payload, .pl_cdr_le);
    try pb.addRaw(ddsz.rtps.parameter.PID_PROTOCOL_VERSION, &.{ 2, 5, 0, 0 });
    try pb.addRaw(ddsz.rtps.parameter.PID_VENDOR_ID, &.{ 0x5a, 0x5a, 0, 0 });
    try pb.addGuid(ddsz.rtps.parameter.PID_PARTICIPANT_GUID, ddsz.Guid.init(prefix, ddsz.EntityId.participant));
    try pb.addDuration(ddsz.rtps.parameter.PID_PARTICIPANT_LEASE_DURATION, types.Duration.fromMillis(3000));
    try pb.addU32(ddsz.rtps.parameter.PID_PARTICIPANT_BUILTIN_ENDPOINTS, ddsz.rtps.parameter.DEFAULT_BUILTIN_ENDPOINTS);
    try pb.addSentinel();
    packet.clearRetainingCapacity();
    builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, prefix, .little);
    try builder.addData(
        ddsz.EntityId.unknown,
        ddsz.EntityId.spdp_writer,
        ddsz.SequenceNumber.fromI64(2),
        null,
        payload.items,
        true,
    );
    try sock.sendTo(.{ .ip = p.local_ip, .port = p.ports.unicast_metatraffic }, packet.items);
    try pumpOne(&p, 300);
    try std.testing.expectEqual(@as(usize, 1), p.participantCount());

    // A SEDP endpoint that depends on the same unknown incompatible PID is
    // not added to the match set.
    var ep_payload: std.ArrayList(u8) = .empty;
    defer ep_payload.deinit(allocator);
    _ = try cdr.beginEncapsulated(allocator, &ep_payload, .pl_cdr_le);
    var eb = ddsz.rtps.parameter.Builder.init(allocator, &ep_payload, .little);
    try eb.addGuid(
        ddsz.rtps.parameter.PID_ENDPOINT_GUID,
        ddsz.Guid.init(prefix, ddsz.EntityId.userWriter(1, false)),
    );
    try eb.addString(ddsz.rtps.parameter.PID_TOPIC_NAME, "ddsz/incompat");
    try eb.addString(ddsz.rtps.parameter.PID_TYPE_NAME, "TestSample");
    try eb.addRaw(0x4015, &.{ 0, 0, 0, 0 });
    try eb.addSentinel();
    packet.clearRetainingCapacity();
    builder = try ddsz.rtps.wire.Builder.init(allocator, &packet, prefix, .little);
    try builder.addData(
        ddsz.EntityId.unknown,
        ddsz.EntityId.sedp_publications_writer,
        ddsz.SequenceNumber.fromI64(1),
        null,
        ep_payload.items,
        true,
    );
    try sock.sendTo(.{ .ip = p.local_ip, .port = p.ports.unicast_metatraffic }, packet.items);
    try pumpOne(&p, 300);
    try std.testing.expectEqual(@as(usize, 0), p.remoteEndpointCount());
}

test "publisher coherent changes cover all contained writers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 222,
        .name = "publisher-coherent",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 222,
        .name = "subscriber-coherent",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const publisher = try p1.createPublisher(.{
        .presentation = .{ .coherent_access = true },
    });
    const subscriber = try p2.createSubscriber(.{
        .presentation = .{ .coherent_access = true },
    });
    const reliable = ddsz.dds.qos.WriterQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    const reliable_reader = ddsz.dds.qos.ReaderQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    const writer_a = try publisher.createDataWriter("ddsz/coherent-a", "TestSample", .{ .qos = reliable });
    const writer_b = try publisher.createDataWriter("ddsz/coherent-b", "TestSample", .{ .qos = reliable });
    const reader_a = try subscriber.createDataReader("ddsz/coherent-a", "TestSample", .{ .qos = reliable_reader });
    const reader_b = try subscriber.createDataReader("ddsz/coherent-b", "TestSample", .{ .qos = reliable_reader });
    try pumpUntilMatched(writer_a, reader_a, &p1, &p2, 3000);
    try pumpUntilMatched(writer_b, reader_b, &p1, &p2, 3000);

    const payload_a = try makePayload(std.testing.allocator, 0xaa);
    defer std.testing.allocator.free(payload_a);
    const payload_b = try makePayload(std.testing.allocator, 0xbb);
    defer std.testing.allocator.free(payload_b);

    try publisher.beginCoherentChanges();
    try writer_a.write(payload_a);
    try writer_b.write(payload_b);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(reader_a.take(std.testing.allocator) == null);
    try std.testing.expect(reader_b.take(std.testing.allocator) == null);

    try publisher.endCoherentChanges();
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const sample_a = reader_a.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample_a.payload);
    const sample_b = reader_b.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample_b.payload);
    try std.testing.expectEqual(@as(u32, 0xaa), try decodePayload(std.testing.allocator, sample_a.payload));
    try std.testing.expectEqual(@as(u32, 0xbb), try decodePayload(std.testing.allocator, sample_b.payload));

    // Nested publisher sets only close on the outermost end.
    try publisher.beginCoherentChanges();
    try publisher.beginCoherentChanges();
    try writer_a.write(payload_a);
    try publisher.endCoherentChanges();
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expect(reader_a.take(std.testing.allocator) == null);
    try publisher.endCoherentChanges();
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const nested = reader_a.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(nested.payload);
    try std.testing.expectEqual(@as(u32, 0xaa), try decodePayload(std.testing.allocator, nested.payload));
}

test "publisher coherent sets carry group sequence numbers" {
    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 223,
        .name = "publisher-group-tags",
        .interface_ip = .{ 127, 0, 0, 1 },
        .multicast = false,
        .announce_interval_ms = 10_000,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();

    const publisher = try p.createPublisher(.{
        .presentation = .{ .coherent_access = true },
    });
    const writer = try publisher.createDataWriter("ddsz/group-tags", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    const payload = try makePayload(std.testing.allocator, 0x1234);
    defer std.testing.allocator.free(payload);

    try publisher.beginCoherentChanges();
    try writer.write(payload);
    try writer.write(payload);
    try publisher.endCoherentChanges();

    const history = writer.historySlice();
    try std.testing.expectEqual(@as(usize, 3), history.len);
    const first = ddsz.dds.coherent.findTags(history[0].inline_qos.?, .little);
    const second = ddsz.dds.coherent.findTags(history[1].inline_qos.?, .little);
    const ecs = ddsz.dds.coherent.findTags(history[2].inline_qos.?, .little);
    try std.testing.expectEqual(@as(?i64, 1), first.set_first);
    try std.testing.expectEqual(@as(?i64, 1), second.set_first);
    try std.testing.expect(first.group_set != null);
    try std.testing.expectEqual(first.group_set, second.group_set);
    try std.testing.expectEqual(first.group_set, first.group_sn);
    try std.testing.expectEqual(first.group_sn.? + 1, second.group_sn.?);
    try std.testing.expectEqual(
        @as(?i64, ddsz.dds.coherent.SEQUENCENUMBER_UNKNOWN),
        ecs.set_first,
    );
    try std.testing.expectEqual(first.group_set, ecs.group_set);
}

test "subscriber group access holds coherent sets until endAccess" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 224,
        .name = "group-access-publisher",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 224,
        .name = "group-access-subscriber",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const presentation = ddsz.dds.qos.Presentation{
        .access_scope = .group,
        .coherent_access = true,
    };
    const publisher = try p1.createPublisher(.{ .presentation = presentation });
    const subscriber = try p2.createSubscriber(.{ .presentation = presentation });
    const reliable = ddsz.dds.qos.WriterQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    const reliable_reader = ddsz.dds.qos.ReaderQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    const writer_a = try publisher.createDataWriter("ddsz/access-a", "TestSample", .{ .qos = reliable });
    const writer_b = try publisher.createDataWriter("ddsz/access-b", "TestSample", .{ .qos = reliable });
    const reader_a = try subscriber.createDataReader("ddsz/access-a", "TestSample", .{ .qos = reliable_reader });
    const reader_b = try subscriber.createDataReader("ddsz/access-b", "TestSample", .{ .qos = reliable_reader });
    try pumpUntilMatched(writer_a, reader_a, &p1, &p2, 3000);
    try pumpUntilMatched(writer_b, reader_b, &p1, &p2, 3000);

    const payload_a = try makePayload(std.testing.allocator, 0xa1);
    defer std.testing.allocator.free(payload_a);
    const payload_b = try makePayload(std.testing.allocator, 0xb2);
    defer std.testing.allocator.free(payload_b);

    try subscriber.beginAccess();
    try publisher.beginCoherentChanges();
    try writer_a.write(payload_a);
    try writer_b.write(payload_b);
    try publisher.endCoherentChanges();
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expect(reader_a.take(std.testing.allocator) == null);
    try std.testing.expect(reader_b.take(std.testing.allocator) == null);

    try subscriber.endAccess();
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const sample_a = reader_a.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample_a.payload);
    const sample_b = reader_b.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample_b.payload);
    try std.testing.expectEqual(@as(u32, 0xa1), try decodePayload(std.testing.allocator, sample_a.payload));
    try std.testing.expectEqual(@as(u32, 0xb2), try decodePayload(std.testing.allocator, sample_b.payload));
}

test "group coherent set waits for every writer end marker" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 225,
        .name = "group-barrier-publisher",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 225,
        .name = "group-barrier-subscriber",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const presentation = ddsz.dds.qos.Presentation{
        .access_scope = .group,
        .coherent_access = true,
    };
    const publisher = try p1.createPublisher(.{ .presentation = presentation });
    const subscriber = try p2.createSubscriber(.{ .presentation = presentation });
    const reliable = ddsz.dds.qos.WriterQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    const reliable_reader = ddsz.dds.qos.ReaderQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    const writer_a = try publisher.createDataWriter("ddsz/barrier-a", "TestSample", .{ .qos = reliable });
    const writer_b = try publisher.createDataWriter("ddsz/barrier-b", "TestSample", .{ .qos = reliable });
    const reader_a = try subscriber.createDataReader("ddsz/barrier-a", "TestSample", .{ .qos = reliable_reader });
    const reader_b = try subscriber.createDataReader("ddsz/barrier-b", "TestSample", .{ .qos = reliable_reader });
    try pumpUntilMatched(writer_a, reader_a, &p1, &p2, 3000);
    try pumpUntilMatched(writer_b, reader_b, &p1, &p2, 3000);

    const payload_a = try makePayload(std.testing.allocator, 0xca);
    defer std.testing.allocator.free(payload_a);
    const payload_b = try makePayload(std.testing.allocator, 0xdb);
    defer std.testing.allocator.free(payload_b);

    try publisher.beginCoherentChanges();
    try writer_a.write(payload_a);
    try writer_b.write(payload_b);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(reader_a.take(std.testing.allocator) == null);
    try std.testing.expect(reader_b.take(std.testing.allocator) == null);

    // Closing one writer is not enough: the publisher group set must wait for
    // the other writer's end marker before any reader sees a member.
    try writer_a.endCoherentSet();
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(reader_a.take(std.testing.allocator) == null);
    try std.testing.expect(reader_b.take(std.testing.allocator) == null);

    try publisher.endCoherentChanges();
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const sample_a = reader_a.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample_a.payload);
    const sample_b = reader_b.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample_b.payload);
    try std.testing.expectEqual(@as(u32, 0xca), try decodePayload(std.testing.allocator, sample_a.payload));
    try std.testing.expectEqual(@as(u32, 0xdb), try decodePayload(std.testing.allocator, sample_b.payload));
}

test "publisher suspend publications batches until resume" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 226,
        .name = "publisher-suspend",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 226,
        .name = "subscriber-suspend",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const publisher = try p1.createPublisher(.{});
    const writer = try publisher.createDataWriter("ddsz/suspend", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 16 },
        },
    });
    const reader = try p2.createReader("ddsz/suspend", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 16 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0x51);
    defer std.testing.allocator.free(payload);

    try publisher.suspendPublications();
    for (0..5) |_| try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 250 * std.time.ns_per_ms);
    try std.testing.expect(reader.take(std.testing.allocator) == null);

    try publisher.resumePublications();
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    var count: usize = 0;
    while (reader.take(std.testing.allocator)) |sample| {
        std.testing.allocator.free(sample.payload);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), count);

    // Nested suspension only resumes on the outermost call.
    try publisher.suspendPublications();
    try publisher.suspendPublications();
    try writer.write(payload);
    try publisher.resumePublications();
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);
    try std.testing.expect(reader.take(std.testing.allocator) == null);
    try publisher.resumePublications();
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const resumed = reader.take(std.testing.allocator) orelse return error.Timeout;
    std.testing.allocator.free(resumed.payload);

    try std.testing.expectError(error.NoSuspendedPublications, publisher.resumePublications());
}

test "publisher wait for acknowledgments covers contained writers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 226,
        .name = "publisher-wait-acks",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 226,
        .name = "subscriber-wait-acks",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const publisher = try p1.createPublisher(.{});
    const writer_a = try publisher.createDataWriter("ddsz/acks-a", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    const writer_b = try publisher.createDataWriter("ddsz/acks-b", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    const reader_a = try p2.createReader("ddsz/acks-a", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    const reader_b = try p2.createReader("ddsz/acks-b", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    try pumpUntilMatched(writer_a, reader_a, &p1, &p2, 3000);
    try pumpUntilMatched(writer_b, reader_b, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0x62);
    defer std.testing.allocator.free(payload);
    try writer_a.write(payload);
    try writer_b.write(payload);

    const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    var acked = false;
    while (types.monotonicNanos() < deadline and !acked) {
        try p1.step(5);
        try p2.step(5);
        acked = try publisher.waitForAcknowledgments(10);
    }
    try std.testing.expect(acked);
}

test "subscriber listener receives data and matched status" {
    const SubListenerCtx = struct {
        data_on_readers: u32 = 0,
        data_available: u32 = 0,
        matched: u32 = 0,
        last_current: u64 = 0,

        fn onDataOnReaders(context: ?*anyopaque, _: *ddsz.Subscriber) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.data_on_readers += 1;
        }

        fn onDataAvailable(context: ?*anyopaque, _: *ddsz.dds.participant.LocalReader) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.data_available += 1;
        }

        fn onMatched(context: ?*anyopaque, _: *ddsz.dds.participant.LocalReader, st: ddsz.dds.status.MatchedStatus) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.matched += 1;
            self.last_current = st.current_count;
        }
    };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 212,
        .name = "subscriber-listener-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 212,
        .name = "subscriber-listener-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var subscriber_ctx: SubListenerCtx = .{};
    const subscriber = try p2.createSubscriberWithListener(.{}, .{
        .context = &subscriber_ctx,
        .on_data_on_readers = SubListenerCtx.onDataOnReaders,
        .on_subscription_matched = SubListenerCtx.onMatched,
    });
    try std.testing.expect(subscriber.getListener() != null);
    const writer = try p1.createWriter("ddsz/listener", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try subscriber.createDataReader("ddsz/listener", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0x71);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(subscriber_ctx.matched > 0);
    try std.testing.expectEqual(@as(u64, 1), subscriber_ctx.last_current);
    try std.testing.expect(subscriber_ctx.data_on_readers > 0);
    try std.testing.expectEqual(@as(u32, 0), subscriber_ctx.data_available);

    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    std.testing.allocator.free(sample.payload);

    // A reader-level listener takes precedence over the subscriber-level
    // on_data_on_readers callback.
    var reader_ctx: SubListenerCtx = .{};
    reader.listener = .{
        .context = &reader_ctx,
        .on_data_available = SubListenerCtx.onDataAvailable,
    };
    try std.testing.expect(reader.getListener() != null);
    const before = subscriber_ctx.data_on_readers;
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(reader_ctx.data_available > 0);
    try std.testing.expectEqual(before, subscriber_ctx.data_on_readers);
}

test "publisher listener receives publication matched" {
    const PubListenerCtx = struct {
        matched: u32 = 0,
        last_current: u64 = 0,

        fn onMatched(context: ?*anyopaque, _: *ddsz.dds.participant.LocalWriter, st: ddsz.dds.status.MatchedStatus) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.matched += 1;
            self.last_current = st.current_count;
        }
    };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 212,
        .name = "publisher-listener-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 212,
        .name = "publisher-listener-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var ctx: PubListenerCtx = .{};
    const publisher = try p1.createPublisherWithListener(.{}, .{
        .context = &ctx,
        .on_publication_matched = PubListenerCtx.onMatched,
    });
    try std.testing.expect(publisher.getListener() != null);
    const writer = try publisher.createDataWriter("ddsz/publisher-listener", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/publisher-listener", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);
    try std.testing.expect(ctx.matched > 0);
    try std.testing.expectEqual(@as(u64, 1), ctx.last_current);
}

test "participant listener receives discovery and removal" {
    const DiscoveryCtx = struct {
        discovered: u32 = 0,
        removed: u32 = 0,
        prefix: ddsz.GuidPrefix = .{},
        name_buf: [64]u8 = undefined,
        name_len: usize = 0,

        fn onDiscovery(
            context: ?*anyopaque,
            _: *ddsz.Participant,
            peer: ddsz.ParticipantDiscoveryInfo,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (!peer.alive) {
                self.removed += 1;
                return;
            }
            self.discovered += 1;
            self.prefix = peer.guid_prefix;
            const len = @min(peer.name().len, self.name_buf.len);
            @memcpy(self.name_buf[0..len], peer.name()[0..len]);
            self.name_len = len;
        }
    };

    var ctx: DiscoveryCtx = .{};
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 212,
        .name = "discovery-listener",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .listener = .{
            .context = &ctx,
            .on_participant_discovery = DiscoveryCtx.onDiscovery,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 212,
        .name = "discovery-peer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    var p2_alive = true;
    defer if (p2_alive) p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);
    try std.testing.expect(ctx.discovered >= 1);
    try std.testing.expect(ctx.prefix.eql(p2.guid_prefix));
    try std.testing.expectEqualStrings("discovery-peer", ctx.name_buf[0..ctx.name_len]);

    p2.deinit();
    p2_alive = false;
    const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and ctx.removed == 0) {
        try p1.step(5);
    }
    try std.testing.expect(ctx.removed >= 1);
}

test "destroying endpoints while the event loop runs does not crash" {
    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "lifecycle-churn",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();
    try p.start();
    defer p.stop();

    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const writer = try p.createWriter("ddsz/churn", "TestSample", .{});
        const reader = try p.createReader("ddsz/churn", "TestSample", .{});
        ddsz.transport.sleepMs(1);
        p.destroyWriter(writer);
        p.destroyReader(reader);
    }
    // Give the event thread a few steps to reap the pending frees.
    ddsz.transport.sleepMs(20);
}

test "subscriber get datareaders filters by state masks" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "datareaders-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "datareaders-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const subscriber = try p2.createSubscriber(.{});
    const writer_a = try p1.createWriter("ddsz/datareaders-a", "TestSample", .{});
    const writer_b = try p1.createWriter("ddsz/datareaders-b", "TestSample", .{});
    const reader_a = try subscriber.createDataReader("ddsz/datareaders-a", "TestSample", .{});
    const reader_b = try subscriber.createDataReader("ddsz/datareaders-b", "TestSample", .{});
    try pumpUntilMatched(writer_a, reader_a, &p1, &p2, 3000);
    try pumpUntilMatched(writer_b, reader_b, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0x81);
    defer std.testing.allocator.free(payload);
    try writer_a.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const not_read: u8 = 0x02;
    const new_view: u8 = 0x01;
    const alive: u8 = 0x01;
    const readers = try subscriber.getDataReadersWithStates(
        std.testing.allocator,
        not_read,
        new_view,
        alive,
    );
    defer std.testing.allocator.free(readers);
    try std.testing.expectEqual(@as(usize, 1), readers.len);
    try std.testing.expect(readers[0] == reader_a);

    const sample = reader_a.take(std.testing.allocator) orelse return error.Timeout;
    std.testing.allocator.free(sample.payload);
    const empty = try subscriber.getDataReadersWithStates(
        std.testing.allocator,
        not_read,
        new_view,
        alive,
    );
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "participant set qos re-announces user data and properties" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "set-qos-a",
        .user_data = "before",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "set-qos-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const before = try p2.snapshotParticipants(std.testing.allocator);
    defer std.testing.allocator.free(before);
    var found_before = false;
    for (before) |peer| {
        if (!peer.guid_prefix.eql(p1.guid_prefix)) continue;
        try std.testing.expectEqualStrings("before", peer.userData());
        found_before = true;
    }
    try std.testing.expect(found_before);

    try p1.setParticipantQos("after", .{
        .properties = &.{.{ .name = "ddsz.runtime", .value = "yes" }},
    });
    const own_qos = p1.getQos();
    try std.testing.expectEqualStrings("after", own_qos.user_data);
    try std.testing.expectEqualStrings("yes", own_qos.properties.properties[0].value);
    try std.testing.expectEqualStrings("set-qos-a", p1.getName());
    try std.testing.expectEqual(@as(u32, 230), p1.domainId());
    try std.testing.expect(p1.guidPrefix().eql(p1.guid_prefix));
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    const after = try p2.snapshotParticipants(std.testing.allocator);
    defer std.testing.allocator.free(after);
    var found_after = false;
    for (after) |peer| {
        if (!peer.guid_prefix.eql(p1.guid_prefix)) continue;
        try std.testing.expectEqualStrings("after", peer.userData());
        found_after = true;
    }
    try std.testing.expect(found_after);

    var props = (try p2.copyParticipantProperties(std.testing.allocator, p1.guid_prefix)) orelse
        return error.Timeout;
    defer props.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("yes", props.find("ddsz.runtime").?);
}

test "participant listener falls back for data and writer status" {
    const FallbackCtx = struct {
        data_available: u32 = 0,
        publication_matched: u32 = 0,

        fn onData(context: ?*anyopaque, _: *ddsz.dds.participant.LocalReader) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.data_available += 1;
        }

        fn onPublicationMatched(
            context: ?*anyopaque,
            _: *ddsz.dds.participant.LocalWriter,
            _: ddsz.dds.status.MatchedStatus,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.publication_matched += 1;
        }
    };

    var writer_ctx: FallbackCtx = .{};
    var reader_ctx: FallbackCtx = .{};
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "participant-fallback-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .listener = .{
            .context = &writer_ctx,
            .on_publication_matched = FallbackCtx.onPublicationMatched,
        },
    });
    defer p1.deinit();
    try std.testing.expect(p1.getListener() != null);
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "participant-fallback-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .listener = .{
            .context = &reader_ctx,
            .on_data_available = FallbackCtx.onData,
        },
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/participant-fallback", "TestSample", .{});
    const reader = try p2.createReader("ddsz/participant-fallback", "TestSample", .{});
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0x91);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(writer_ctx.publication_matched > 0);
    try std.testing.expect(reader_ctx.data_available > 0);

    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    std.testing.allocator.free(sample.payload);
}

test "publisher and subscriber set qos affects future endpoints" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "set-qos-pubsub-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "set-qos-pubsub-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const publisher = try p1.createPublisher(.{ .partition = "before" });
    const subscriber = try p2.createSubscriber(.{ .partition = "before" });
    const writer_before = try publisher.createDataWriter("ddsz/set-qos-a", "TestSample", .{});
    const reader_before = try subscriber.createDataReader("ddsz/set-qos-a", "TestSample", .{});

    try publisher.setQos(.{ .partition = "after", .group_data = &.{ 1, 2, 3 } });
    try subscriber.setQos(.{ .partition = "after", .group_data = &.{ 4, 5 } });
    const writer_after = try publisher.createDataWriter("ddsz/set-qos-b", "TestSample", .{});
    const reader_after = try subscriber.createDataReader("ddsz/set-qos-b", "TestSample", .{});

    try std.testing.expectEqualStrings("before", writer_before.qos.partition);
    try std.testing.expectEqualStrings("before", reader_before.qos.partition);
    try std.testing.expectEqualStrings("after", writer_after.qos.partition);
    try std.testing.expectEqualStrings("after", reader_after.qos.partition);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, publisher.qos.group_data);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5 }, subscriber.qos.group_data);
}

test "publisher get datawriters and participant data lookup" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "api-lookup-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "api-lookup-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const publisher = try p1.createPublisher(.{});
    const writer_a = try publisher.createDataWriter("ddsz/api-a", "TestSample", .{});
    const writer_b = try publisher.createDataWriter("ddsz/api-b", "TestSample", .{});
    const writers = try publisher.getDataWriters(std.testing.allocator);
    defer std.testing.allocator.free(writers);
    try std.testing.expectEqual(@as(usize, 2), writers.len);
    try std.testing.expect(writers[0] == writer_a or writers[0] == writer_b);
    try std.testing.expect(writers[1] == writer_a or writers[1] == writer_b);

    const peer = p1.discoveredParticipantData(p2.guid_prefix) orelse return error.Timeout;
    try std.testing.expect(peer.guid_prefix.eql(p2.guid_prefix));
    try std.testing.expectEqualStrings("api-lookup-b", peer.name());
    try std.testing.expect(p1.discoveredParticipantData(.{ .bytes = [_]u8{0xde} ** 12 }) == null);
}

test "status mask gates listener callbacks but not status changes" {
    const MaskCtx = struct {
        matched: u32 = 0,
        last_current: u64 = 0,

        fn onMatched(
            context: ?*anyopaque,
            _: *ddsz.dds.participant.LocalWriter,
            st: ddsz.dds.status.MatchedStatus,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.matched += 1;
            self.last_current = st.current_count;
        }
    };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "status-mask-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "status-mask-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var ctx: MaskCtx = .{};
    const writer = try p1.createWriter("ddsz/status-mask", "TestSample", .{});
    writer.setListener(.{ .context = &ctx, .on_publication_matched = MaskCtx.onMatched });
    writer.setStatusMask(0);
    try std.testing.expectEqual(@as(u32, 0), writer.statusMask());

    const reader_a = try p2.createReader("ddsz/status-mask", "TestSample", .{});
    try pumpUntilMatched(writer, reader_a, &p1, &p2, 3000);
    try std.testing.expect(reader_a.statusCondition().triggerValue());
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u32, 0), ctx.matched);
    const matched_bit = ddsz.dds.status.bit(.publication_matched);
    try std.testing.expect((writer.statusChanges() & matched_bit) != 0);

    const status_before = writer.readStatus();
    try std.testing.expectEqual(@as(u64, 1), status_before.publication_matched.current_count);
    try std.testing.expectEqual(@as(u32, 0), writer.statusChanges());

    writer.setStatusMask(ddsz.dds.status.all_mask);
    const reader_b = try p2.createReader("ddsz/status-mask", "TestSample", .{});
    try pumpUntilMatched(writer, reader_b, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);
    try std.testing.expect(ctx.matched > 0);
    try std.testing.expectEqual(@as(u64, 2), ctx.last_current);
}

test "runtime listener setters and clearing" {
    const RuntimeCtx = struct {
        matched: u32 = 0,
        data: u32 = 0,

        fn onMatched(
            context: ?*anyopaque,
            _: *ddsz.dds.participant.LocalWriter,
            _: ddsz.dds.status.MatchedStatus,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.matched += 1;
        }

        fn onData(context: ?*anyopaque, _: *ddsz.dds.participant.LocalReader) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.data += 1;
        }
    };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "runtime-listener-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "runtime-listener-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var pub_ctx: RuntimeCtx = .{};
    var data_ctx: RuntimeCtx = .{};
    const publisher = try p1.createPublisher(.{});
    publisher.setListener(.{ .context = &pub_ctx, .on_publication_matched = RuntimeCtx.onMatched });
    try std.testing.expect(publisher.getListener() != null);

    const writer = try publisher.createDataWriter("ddsz/runtime-listener", "TestSample", .{});
    const reader = try p2.createReader("ddsz/runtime-listener", "TestSample", .{});
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);
    try std.testing.expect(pub_ctx.matched > 0);

    publisher.setListener(null);
    try std.testing.expect(publisher.getListener() == null);
    const matched_before = pub_ctx.matched;
    const reader_b = try p2.createReader("ddsz/runtime-listener", "TestSample", .{});
    try pumpUntilMatched(writer, reader_b, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);
    try std.testing.expectEqual(matched_before, pub_ctx.matched);

    p2.setListener(.{ .context = &data_ctx, .on_data_available = RuntimeCtx.onData });
    const payload = try makePayload(std.testing.allocator, 0xa2);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(data_ctx.data > 0);

    p2.setListener(null);
    try std.testing.expect(p2.getListener() == null);
    const data_before = data_ctx.data;
    try writer.write(payload);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expectEqual(data_before, data_ctx.data);
}

test "untyped writeAt applies and restores the source timestamp" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "write-at-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "write-at-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/write-at", "TestSample", .{});
    const reader = try p2.createReader("ddsz/write-at", "TestSample", .{});
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(std.testing.allocator, 0xb3);
    defer std.testing.allocator.free(payload);
    const timestamp = types.Timestamp{ .seconds = 1234, .fraction = 0 };
    try writer.writeAt(payload, timestamp);
    try std.testing.expect(writer.sourceTimestamp() == null);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    const sample = received orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqual(@as(i32, 1234), sample.timestamp.seconds);
}

test "filtered reader advertises its content filter" {
    const FilteredSample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "content-filter-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "content-filter-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(FilteredSample).init(&p1, "ddsz/content-filter", "FilteredSample", .{});
    defer writer.deinit();
    var reader = try ddsz.TypedReader(FilteredSample).initFilteredWithParams(
        &p2,
        "ddsz/content-filter",
        "FilteredSample",
        .{},
        "value > %0",
        &.{"5"},
    );
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const infos = try p1.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .reader) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/content-filter")) continue;
        try std.testing.expectEqualStrings("DDSSQL", info.content_filter.filter_class_name);
        try std.testing.expectEqualStrings("ddsz/content-filter", info.content_filter.related_topic_name);
        try std.testing.expectEqualStrings("value > %0", info.content_filter.filter_expression);
        try std.testing.expectEqual(@as(usize, 1), info.content_filter.parameters.len);
        try std.testing.expectEqualStrings("5", info.content_filter.parameters[0]);
        found = true;
    }
    try std.testing.expect(found);
}

test "writer content filter results override local evaluation" {
    const FilteredSample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "cf-info-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "cf-info-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(FilteredSample).init(&p1, "ddsz/cf-info", "FilteredSample", .{});
    defer writer.deinit();
    var reader = try ddsz.TypedReader(FilteredSample).initFiltered(
        &p2,
        "ddsz/cf-info",
        "FilteredSample",
        .{},
        "value > 5",
    );
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);
    const signature = reader.local.content_filter_signature orelse return error.MissingSignature;

    var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
    defer sock.close();

    const send = struct {
        fn packet(
            allocator: std.mem.Allocator,
            sock_: *ddsz.transport.Socket,
            dest: ddsz.transport.Address,
            source_prefix: ddsz.GuidPrefix,
            writer_id: ddsz.EntityId,
            sn: i64,
            result: bool,
            signature_: [16]u8,
            value: u32,
        ) !void {
            var info_buf: std.ArrayList(u8) = .empty;
            defer info_buf.deinit(allocator);
            try ddsz.dds.content_filter.encodeFilterInfo(
                allocator,
                &info_buf,
                &.{signature_},
                &.{result},
                .little,
            );
            var qos_buf: std.ArrayList(u8) = .empty;
            defer qos_buf.deinit(allocator);
            var qb = ddsz.rtps.parameter.Builder.init(allocator, &qos_buf, .little);
            try qb.addRaw(ddsz.rtps.parameter.PID_CONTENT_FILTER_INFO, info_buf.items);
            try qb.addSentinel();
            const payload = try makePayload(allocator, value);
            defer allocator.free(payload);
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(allocator);
            var builder = try ddsz.rtps.wire.Builder.init(allocator, &bytes, source_prefix, .little);
            try builder.addData(
                ddsz.EntityId.unknown,
                writer_id,
                ddsz.SequenceNumber.fromI64(sn),
                qos_buf.items,
                payload,
                false,
            );
            try sock_.sendTo(dest, bytes.items);
        }
    };

    const dest = ddsz.transport.Address{
        .ip = p2.local_ip,
        .port = p2.ports.unicast_user,
    };
    // Locally matching payload, but the writer reports a filter miss.
    try send.packet(
        std.testing.allocator,
        &sock,
        dest,
        p1.guid_prefix,
        writer.local.guid.entity,
        1,
        false,
        signature,
        10,
    );
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    try std.testing.expect(reader.local.take(std.testing.allocator) == null);

    // Locally non-matching payload, but the writer reports a filter hit.
    try send.packet(
        std.testing.allocator,
        &sock,
        dest,
        p1.guid_prefix,
        writer.local.guid.entity,
        2,
        true,
        signature,
        1,
    );
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const sample = reader.local.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqual(@as(u32, 1), try decodePayload(std.testing.allocator, sample.payload));
}

test "typed writer filters samples for remote content-filtered readers" {
    const FilteredSample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "writer-side-filter",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "writer-side-filter-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(FilteredSample).init(&p1, "ddsz/writer-filter", "FilteredSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(FilteredSample).initFiltered(
        &p2,
        "ddsz/writer-filter",
        "FilteredSample",
        .{ .qos = .{ .reliability = .{ .kind = .best_effort } } },
        "value > 5",
    );
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);

    // Keep the advertised filter signature but drop the local callback: only
    // writer-provided PID_CONTENT_FILTER_INFO can filter now.
    reader.local.setFilter(null, null);

    try writer.write(.{ .value = 10 });
    try writer.write(.{ .value = 1 });
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var received: [4]FilteredSample = undefined;
    var count: usize = 0;
    while (count < received.len and try reader.take(&received[count])) : (count += 1) {}
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 10), received[0].value);
}

test "builtin subscriber exposes discovery readers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "builtin-subscriber-peer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "builtin-subscriber-local",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    const builtin_subscriber = p2.getBuiltinSubscriber();
    try pumpUntilDiscovered(&p1, &p2, 3000);
    const readers = try builtin_subscriber.getDataReaders(std.testing.allocator);
    defer std.testing.allocator.free(readers);
    try std.testing.expectEqual(@as(usize, 4), readers.len);
    try std.testing.expect(builtin_subscriber.participantReader() != null);
    try std.testing.expect(builtin_subscriber.topicReader() != null);
    try std.testing.expect(builtin_subscriber.publicationReader() != null);
    try std.testing.expect(builtin_subscriber.subscriptionReader() != null);

    const reader = builtin_subscriber.participantReader().?;
    try pump(&p1, &p2, types.monotonicNanos() + 100 * std.time.ns_per_ms);
    var found = false;
    while (reader.take()) |sample| {
        defer ddsz.dds.builtin.freeSample(std.testing.allocator, sample);
        switch (sample) {
            .participant => |peer| {
                if (peer.guid_prefix.eql(p1.guid_prefix)) {
                    try std.testing.expectEqualStrings("builtin-subscriber-peer", peer.name);
                    try std.testing.expect(peer.alive);
                    found = true;
                }
            },
            else => {},
        }
    }
    try std.testing.expect(found);
}

test "keyed typed writer filters samples for remote readers" {
    const KeyedFilteredSample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "keyed-writer-filter",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "keyed-writer-filter-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(KeyedFilteredSample, &.{"id"}).init(
        &p1,
        "ddsz/keyed-writer-filter",
        "KeyedFilteredSample",
        .{ .qos = .{ .reliability = .{ .kind = .best_effort } } },
    );
    defer writer.deinit();
    var reader = try ddsz.TypedReader(KeyedFilteredSample).initFilteredWithKeyFields(
        &p2,
        "ddsz/keyed-writer-filter",
        "KeyedFilteredSample",
        .{ .qos = .{ .reliability = .{ .kind = .best_effort } } },
        "value > 5",
        &.{"id"},
    );
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);

    reader.local.setFilter(null, null);

    try writer.writeKeyed(.{ .id = 1, .value = 10 });
    try writer.writeKeyed(.{ .id = 1, .value = 1 });
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var received: [4]KeyedFilteredSample = undefined;
    var count: usize = 0;
    while (count < received.len and try reader.take(&received[count])) : (count += 1) {}
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 10), received[0].value);
}

test "transient writer replays after the writer is deleted" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "transient-retired-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();

    const writer = try p1.createWriter("ddsz/transient-retired", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    var value: u32 = 1;
    while (value <= 3) : (value += 1) {
        const payload = try makePayload(std.testing.allocator, value);
        defer std.testing.allocator.free(payload);
        try writer.write(payload);
    }
    p1.destroyWriter(writer);

    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "transient-retired-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    const reader = try p2.createReader("ddsz/transient-retired", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: [4]u32 = undefined;
    var count: usize = 0;
    while (types.monotonicNanos() < deadline and count < 3) {
        try p1.step(5);
        try p2.step(5);
        if (reader.take(std.testing.allocator)) |sample| {
            defer std.testing.allocator.free(sample.payload);
            received[count] = try decodePayload(std.testing.allocator, sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqual(@as(u32, 1), received[0]);
    try std.testing.expectEqual(@as(u32, 2), received[1]);
    try std.testing.expectEqual(@as(u32, 3), received[2]);
}

test "durability service cleanup delay releases a retired writer" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "transient-cleanup-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();

    const writer = try p1.createWriter("ddsz/transient-cleanup", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient },
            .history = .{ .kind = .keep_last, .depth = 8 },
            .durability_service = .{
                .enabled = true,
                .cleanup_delay = types.Duration.fromMillis(100),
                .history = .{ .kind = .keep_last, .depth = 8 },
            },
        },
    });
    const payload = try makePayload(std.testing.allocator, 0xc4);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    p1.destroyWriter(writer);

    const cleanup_deadline = types.monotonicNanos() + 300 * std.time.ns_per_ms;
    while (types.monotonicNanos() < cleanup_deadline) {
        try p1.step(5);
    }

    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "transient-cleanup-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    const reader = try p2.createReader("ddsz/transient-cleanup", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expect(reader.take(std.testing.allocator) == null);
}

test "inconsistent topic status tracks mismatched remote types" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "inconsistent-topic-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "inconsistent-topic-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const topic = try p1.createTopic("ddsz/inconsistent-topic", "TypeA", .{});
    _ = try p2.createWriter("ddsz/inconsistent-topic", "TypeB", .{});
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    const first = topic.getInconsistentTopicStatus();
    try std.testing.expect(first.total_count >= 1);
    try std.testing.expect(first.total_count_change >= 1);
    const second = topic.readInconsistentTopicStatus();
    try std.testing.expect(second.total_count >= 1);
    try std.testing.expect(topic.getInconsistentTopicStatus().total_count_change == 0);
}

test "topic status condition triggers on inconsistent topic" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "topic-condition-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "topic-condition-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const topic = try p1.createTopic("ddsz/topic-condition", "TypeA", .{});
    var condition = topic.statusCondition();
    condition.setEnabledStatuses(ddsz.dds.status.bit(.inconsistent_topic));
    try std.testing.expect(!condition.triggerValue());

    _ = try p2.createWriter("ddsz/topic-condition", "TypeB", .{});
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expect(condition.triggerValue());

    _ = topic.readInconsistentTopicStatus();
    try std.testing.expect(!condition.triggerValue());
}

const TopicListenerState = struct {
    count: u32 = 0,
    total_count: u64 = 0,
    total_count_change: u64 = 0,
    locking_api_ok: bool = false,
};

fn topicInconsistentCallback(
    context: ?*anyopaque,
    topic: *ddsz.dds.participant.Topic,
    st: ddsz.dds.status.InconsistentTopicStatus,
) void {
    const state: *TopicListenerState = @ptrCast(@alignCast(context.?));
    state.count += 1;
    state.total_count = st.total_count;
    state.total_count_change = st.total_count_change;
    // Locking topic APIs from the callback must not deadlock: dispatch runs
    // outside the participant mutex.
    const live = topic.getInconsistentTopicStatus();
    state.locking_api_ok = live.total_count >= st.total_count;
}

test "topic listener receives inconsistent topic callbacks" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "topic-listener-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "topic-listener-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const topic = try p1.createTopic("ddsz/topic-listener", "TypeA", .{});
    var state = TopicListenerState{};
    const listener = ddsz.dds.topic.TopicListener{
        .context = &state,
        .on_inconsistent_topic = topicInconsistentCallback,
    };
    topic.setListener(&listener);
    try std.testing.expect(topic.getListener() == &listener);

    _ = try p2.createWriter("ddsz/topic-listener", "TypeB", .{});
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    try std.testing.expect(state.count >= 1);
    try std.testing.expect(state.total_count >= 1);
    try std.testing.expect(state.total_count_change >= 1);
    try std.testing.expect(state.locking_api_ok);

    topic.setListener(null);
    try std.testing.expect(topic.getListener() == null);
}

test "topic deletion is blocked while a status condition is attached" {
    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "topic-condition-delete",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();

    const topic = try p.createTopic("ddsz/topic-condition-delete", "TypeA", .{});
    var condition = topic.statusCondition();
    var wait_set = ddsz.dds.waitset.WaitSet.init(std.testing.allocator);
    defer wait_set.deinit();
    try wait_set.add(.{ .status = &condition });

    try std.testing.expectError(error.TopicInUse, p.deleteTopic(topic));
    wait_set.remove(.{ .status = &condition });
    try p.deleteTopic(topic);
}

test "content filtered topic entity lifecycle and advertisement" {
    const CftSample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 231,
        .name = "cft-entity-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 231,
        .name = "cft-entity-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer_topic = try p1.createTopic("ddsz/cft-entity", "CftSample", .{});
    const reader_topic = try p2.createTopic("ddsz/cft-entity", "CftSample", .{});
    const cft = try p2.createContentFilteredTopic(
        "ddsz/cft-entity-filtered",
        reader_topic,
        "value > %0",
        &.{"5"},
    );

    try std.testing.expectEqualStrings("ddsz/cft-entity-filtered", cft.getName());
    try std.testing.expectEqualStrings("CftSample", cft.getTypeName());
    try std.testing.expect(cft.getRelatedTopic() == reader_topic);
    try std.testing.expectEqualStrings("value > %0", cft.getFilterExpression());
    try std.testing.expectEqual(@as(usize, 1), cft.getExpressionParameters().len);
    try std.testing.expectEqualStrings("5", cft.getExpressionParameters()[0]);
    try std.testing.expect(cft.getParticipant() == &p2);

    const description = p2.lookupTopicDescription("ddsz/cft-entity-filtered") orelse return error.MissingTopicDescription;
    switch (description) {
        .content_filtered_topic => |found| try std.testing.expect(found == cft),
        .topic, .multi_topic => return error.WrongTopicDescription,
    }
    const related = p2.lookupTopicDescription("ddsz/cft-entity") orelse return error.MissingTopicDescription;
    switch (related) {
        .topic => |found| try std.testing.expect(found == reader_topic),
        .content_filtered_topic, .multi_topic => return error.WrongTopicDescription,
    }

    try std.testing.expectError(
        error.PreconditionNotMet,
        p2.createTopic("ddsz/cft-entity-filtered", "CftSample", .{}),
    );
    try std.testing.expectError(
        error.PreconditionNotMet,
        p2.createContentFilteredTopic("ddsz/cft-entity", reader_topic, "value > 1", &.{}),
    );
    try std.testing.expectError(error.TopicInUse, p2.deleteTopic(reader_topic));

    var writer = try ddsz.TypedWriter(CftSample).init(&p1, "ddsz/cft-entity", "CftSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(CftSample).initOnContentFilteredTopic(&p2, cft, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    var reader_alive = true;
    defer if (reader_alive) reader.deinit();
    try std.testing.expect(reader.local.getTopicDescription().?.content_filtered_topic == cft);
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);

    const infos = try p1.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .reader) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/cft-entity")) continue;
        try std.testing.expectEqualStrings("ddsz/cft-entity-filtered", info.content_filter.content_filtered_topic_name);
        try std.testing.expectEqualStrings("ddsz/cft-entity", info.content_filter.related_topic_name);
        try std.testing.expectEqualStrings("DDSSQL", info.content_filter.filter_class_name);
        try std.testing.expectEqualStrings("value > %0", info.content_filter.filter_expression);
        try std.testing.expectEqual(@as(usize, 1), info.content_filter.parameters.len);
        try std.testing.expectEqualStrings("5", info.content_filter.parameters[0]);
        found = true;
    }
    try std.testing.expect(found);

    try std.testing.expectError(error.TopicInUse, p2.deleteContentFilteredTopic(cft));
    reader.deinit();
    reader_alive = false;
    try p2.deleteContentFilteredTopic(cft);
    try p2.deleteTopic(reader_topic);
    try p1.deleteTopic(writer_topic);
}

test "content filtered topic updates expression parameters" {
    const CftSample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "cft-params-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "cft-params-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/cft-params", "CftSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(writer);

    const topic = try p2.createTopic("ddsz/cft-params", "CftSample", .{});
    const cft = try p2.createContentFilteredTopic(
        "ddsz/cft-params-filtered",
        topic,
        "value > %0",
        &.{"100"},
    );
    var reader = try ddsz.TypedReader(CftSample).initOnContentFilteredTopic(&p2, cft, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer, reader.local, &p1, &p2, 3000);

    for ([_]u32{ 50, 150, 250 }) |value| {
        const payload = try makePayload(std.testing.allocator, value);
        defer std.testing.allocator.free(payload);
        try p1.writeUserSample(writer, payload);
    }
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);
    var received: [8]CftSample = undefined;
    var count: usize = 0;
    while (count < received.len and try reader.take(&received[count])) : (count += 1) {}
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u32, 150), received[0].value);
    try std.testing.expectEqual(@as(u32, 250), received[1].value);

    try cft.setExpressionParameters(&.{"200"});
    const filter = reader.local.contentFilter() orelse return error.MissingFilter;
    try std.testing.expectEqual(@as(usize, 1), filter.expression_parameters.len);
    try std.testing.expectEqualStrings("200", filter.expression_parameters[0]);

    for ([_]u32{ 150, 250, 350 }) |value| {
        const payload = try makePayload(std.testing.allocator, value);
        defer std.testing.allocator.free(payload);
        try p1.writeUserSample(writer, payload);
    }
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);
    count = 0;
    while (count < received.len and try reader.take(&received[count])) : (count += 1) {}
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u32, 250), received[0].value);
    try std.testing.expectEqual(@as(u32, 350), received[1].value);

    // The re-announced endpoint carries the new parameters.
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const infos = try p1.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, infos);
    var found = false;
    for (infos) |info| {
        if (info.kind != .reader) continue;
        if (!std.mem.eql(u8, info.topic_name, "ddsz/cft-params")) continue;
        if (!std.mem.eql(u8, info.content_filter.content_filtered_topic_name, "ddsz/cft-params-filtered")) continue;
        try std.testing.expectEqual(@as(usize, 1), info.content_filter.parameters.len);
        try std.testing.expectEqualStrings("200", info.content_filter.parameters[0]);
        found = true;
    }
    try std.testing.expect(found);
}

test "untyped content filtered topic reader uses writer filter info" {
    const CftSample = struct { value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .name = "cft-untyped-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .name = "cft-untyped-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const topic = try p2.createTopic("ddsz/cft-untyped", "CftSample", .{});
    const cft = try p2.createContentFilteredTopic(
        "ddsz/cft-untyped-filtered",
        topic,
        "value > %0",
        &.{"5"},
    );
    const reader = try p2.createReaderOnContentFilteredTopic(cft, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    var reader_alive = true;
    defer if (reader_alive) p2.destroyReader(reader);

    var writer = try ddsz.TypedWriter(CftSample).init(&p1, "ddsz/cft-untyped", "CftSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    try pumpUntilMatched(writer.local, reader, &p1, &p2, 3000);

    try writer.write(.{ .value = 10 });
    try writer.write(.{ .value = 1 });
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var values: [4]u32 = undefined;
    var count: usize = 0;
    while (count < values.len) {
        const sample = reader.take(std.testing.allocator) orelse break;
        defer std.testing.allocator.free(sample.payload);
        values[count] = try decodePayload(std.testing.allocator, sample.payload);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 10), values[0]);

    // Changing the description parameters must update the writer's cached
    // filter too; the untyped reader has no local evaluator.
    try cft.setExpressionParameters(&.{"10"});
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);
    try writer.write(.{ .value = 10 });
    try writer.write(.{ .value = 20 });
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    count = 0;
    while (count < values.len) {
        const sample = reader.take(std.testing.allocator) orelse break;
        defer std.testing.allocator.free(sample.payload);
        values[count] = try decodePayload(std.testing.allocator, sample.payload);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 20), values[0]);

    reader_alive = false;
    p2.destroyReader(reader);
}

test "subscriber creates readers on a TopicDescription" {
    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 230,
        .name = "topic-description-subscriber",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();

    const topic = try p.createTopic("ddsz/topic-description", "TdSample", .{});
    const cft = try p.createContentFilteredTopic(
        "ddsz/topic-description-filtered",
        topic,
        "value > 0",
        &.{},
    );
    const subscriber = try p.createSubscriber(.{});
    defer p.deleteSubscriber(subscriber) catch {};

    const plain = try subscriber.createDataReaderOnTopicDescription(.{ .topic = topic }, .{});
    try std.testing.expect(plain.topic_ref == topic);
    try std.testing.expect(plain.cft_ref == null);
    try std.testing.expect(plain.getTopicDescription().?.topic == topic);
    subscriber.deleteDataReader(plain);

    const filtered = try subscriber.createDataReaderOnTopicDescription(.{ .content_filtered_topic = cft }, .{});
    try std.testing.expect(filtered.cft_ref == cft);
    try std.testing.expect(filtered.contentFilter() != null);
    try std.testing.expect(filtered.getTopicDescription().?.content_filtered_topic == cft);
    subscriber.deleteDataReader(filtered);
}

test "dynamic data writer and reader round-trip" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const inner = try builder.structType("DynInner", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "label", .type = &ddsz.dds.dynamic_data.string_type },
    });
    const tags_type = try builder.sequenceType(&ddsz.dds.dynamic_data.uint32_type, 0);
    const pair_type = try builder.arrayType(&ddsz.dds.dynamic_data.uint16_type, 2);
    const color_type = try builder.enumType("DynColor", &.{
        .{ .name = "RED", .value = 0 },
        .{ .name = "GREEN", .value = 1 },
        .{ .name = "BLUE", .value = 2 },
    });
    const variant_type = try builder.unionType("DynVariant", color_type, &.{
        .{ .labels = &.{0}, .member = .{ .name = "number", .type = &ddsz.dds.dynamic_data.uint32_type } },
        .{ .labels = &.{1}, .member = .{ .name = "text", .type = &ddsz.dds.dynamic_data.string_type } },
    }, null);
    const map_type = try builder.mapType(
        &ddsz.dds.dynamic_data.string_type,
        &ddsz.dds.dynamic_data.uint32_type,
        0,
    );
    const dyn_type = try builder.structType("DynRuntime", &.{
        .{ .name = "seq", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "ratio", .type = &ddsz.dds.dynamic_data.float64_type },
        .{ .name = "inner", .type = inner },
        .{ .name = "tags", .type = tags_type },
        .{ .name = "pair", .type = pair_type },
        .{ .name = "color", .type = color_type },
        .{ .name = "variant", .type = variant_type },
        .{ .name = "attrs", .type = map_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 231,
        .name = "dynamic-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 231,
        .name = "dynamic-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-runtime", "DynRuntime", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-runtime", "DynRuntime", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);
    // The combined type (nested struct, enum, union, sequence, array, map)
    // fits the runtime TypeInformation builder.
    try std.testing.expect(p2.knownTypeCount() > 0);

    const inner_values = [_]ddsz.DynamicValue{
        .{ .uint = 7 },
        .{ .string = "hello" },
    };
    const tag_values = [_]ddsz.DynamicValue{
        .{ .uint = 1 },
        .{ .uint = 2 },
        .{ .uint = 3 },
    };
    const pair_values = [_]ddsz.DynamicValue{
        .{ .uint = 9 },
        .{ .uint = 8 },
    };
    const variant_payload = ddsz.DynamicValue{ .string = "payload" };
    const map_entries = [_]ddsz.DynamicMapEntry{
        .{ .key = .{ .string = "alpha" }, .value = .{ .uint = 1 } },
        .{ .key = .{ .string = "beta" }, .value = .{ .uint = 2 } },
    };
    const values = [_]ddsz.DynamicValue{
        .{ .uint = 42 },
        .{ .float = 0.5 },
        .{ .struct_value = &inner_values },
        .{ .sequence = &tag_values },
        .{ .array_value = &pair_values },
        .{ .enum_value = 2 },
        .{ .union_value = .{ .discriminator = 1, .value = &variant_payload } },
        .{ .map_value = &map_entries },
    };
    try writer.write(.{ .struct_value = &values });
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var data = (try reader.take(allocator)) orelse return error.Timeout;
    defer data.deinit();
    try std.testing.expectEqual(@as(u64, 42), data.field("seq").?.uint);
    try std.testing.expectEqual(@as(f64, 0.5), data.field("ratio").?.float);
    const inner_data = data.field("inner").?.struct_value;
    try std.testing.expectEqual(@as(u64, 7), inner_data[0].uint);
    try std.testing.expectEqualStrings("hello", inner_data[1].string);
    const tags = data.field("tags").?.sequence;
    try std.testing.expectEqual(@as(usize, 3), tags.len);
    try std.testing.expectEqual(@as(u64, 3), tags[2].uint);
    const pair = data.field("pair").?.array_value;
    try std.testing.expectEqual(@as(usize, 2), pair.len);
    try std.testing.expectEqual(@as(u64, 8), pair[1].uint);
    try std.testing.expectEqual(@as(i64, 2), data.field("color").?.enum_value);
    try std.testing.expectEqual(@as(i64, 1), color_type.enumLiteralValue("GREEN").?);
    const variant = data.field("variant").?.union_value;
    try std.testing.expectEqual(@as(i64, 1), variant.discriminator);
    try std.testing.expectEqualStrings("payload", variant.value.string);
    const attrs = data.field("attrs").?.map_value;
    try std.testing.expectEqual(@as(usize, 2), attrs.len);
    try std.testing.expectEqualStrings("beta", attrs[1].key.string);
    try std.testing.expectEqual(@as(u64, 2), attrs[1].value.uint);
}

test "dynamic optional members over XCDR2" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("DynOptional", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "maybe", .type = &ddsz.dds.dynamic_data.uint32_type, .optional = true },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 229,
        .name = "dynamic-optional-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 229,
        .name = "dynamic-optional-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-optional", "DynOptional", dyn_type, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .data_representation = 2,
        },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-optional", "DynOptional", dyn_type, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .data_representation = 2,
        },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    const absent = [_]ddsz.DynamicValue{ .{ .uint = 1 }, .none };
    try writer.write(.{ .struct_value = &absent });
    const present = [_]ddsz.DynamicValue{ .{ .uint = 2 }, .{ .uint = 9 } };
    try writer.write(.{ .struct_value = &present });
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var seen_absent = false;
    var seen_present = false;
    var taken: usize = 0;
    while (taken < 2) : (taken += 1) {
        var data = (try reader.take(allocator)) orelse break;
        defer data.deinit();
        const id = data.field("id").?.uint;
        const maybe = data.field("maybe").?;
        if (id == 1) {
            switch (maybe) {
                .none => seen_absent = true,
                else => return error.ExpectedAbsentOptional,
            }
        } else if (id == 2) {
            try std.testing.expectEqual(@as(u64, 9), maybe.uint);
            seen_present = true;
        }
    }
    try std.testing.expect(seen_absent);
    try std.testing.expect(seen_present);
}

test "dynamic keyed writer and reader" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("DynKeyed", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type, .key = true },
        .{ .name = "name", .type = &ddsz.dds.dynamic_data.string_type, .key = true },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 228,
        .name = "dynamic-keyed-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 228,
        .name = "dynamic-keyed-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-keyed", "DynKeyed", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-keyed", "DynKeyed", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    const values = [_]ddsz.DynamicValue{
        .{ .uint = 7 },
        .{ .string = "alpha" },
        .{ .uint = 42 },
    };
    const value = ddsz.DynamicValue{ .struct_value = &values };
    const expected = try writer.lookupInstance(value);
    const reader_hash = try reader.lookupInstance(value);
    try std.testing.expectEqualSlices(u8, &expected, &reader_hash);

    try writer.write(value);
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);
    var data = (try reader.take(allocator)) orelse return error.Timeout;
    defer data.deinit();
    try std.testing.expectEqualSlices(u8, &expected, &data.instance_handle);
    try std.testing.expectEqual(ddsz.InstanceState.alive, data.instance_state);
    try std.testing.expectEqual(@as(u64, 42), data.field("value").?.uint);
    try std.testing.expectEqualSlices(u8, &expected, &data.info.instance_handle);
    try std.testing.expectEqual(ddsz.SampleState.not_read, data.info.sample_state);
    try std.testing.expect(data.info.valid);

    // get_key_value decodes the cached key bytes; non-key members default.
    var key_value = (try reader.getKeyValue(expected)) orelse return error.MissingKeyValue;
    defer key_value.deinit();
    try std.testing.expectEqual(@as(u64, 7), key_value.field("id").?.uint);
    try std.testing.expectEqualStrings("alpha", key_value.field("name").?.string);
    try std.testing.expectEqual(@as(u64, 0), key_value.field("value").?.uint);

    try writer.dispose(value);
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);
    var disposed = (try reader.take(allocator)) orelse return error.Timeout;
    defer disposed.deinit();
    try std.testing.expectEqualSlices(u8, &expected, &disposed.instance_handle);
    try std.testing.expectEqual(ddsz.InstanceState.disposed, disposed.instance_state);
    try std.testing.expectEqual(@as(usize, 0), disposed.values.len);
    try std.testing.expect(!disposed.info.valid);
    try std.testing.expectEqual(ddsz.InstanceState.disposed, disposed.info.instance_state);
}

test "dynamic reader on a content filtered topic" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("DynFilterSample", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "label", .type = &ddsz.dds.dynamic_data.string_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 227,
        .name = "dynamic-filter-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 227,
        .name = "dynamic-filter-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-filter", "DynFilterSample", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();

    const topic = try p2.createTopic("ddsz/dyn-filter", "DynFilterSample", .{});
    const cft = try p2.createContentFilteredTopic(
        "ddsz/dyn-filter-cft",
        topic,
        "value > %0",
        &.{"100"},
    );
    var reader = try ddsz.DynamicReader.initOnContentFilteredTopic(&p2, cft, dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    for ([_]u32{ 50, 150, 250 }) |value| {
        const values = [_]ddsz.DynamicValue{
            .{ .uint = value },
            .{ .string = "ok" },
        };
        try writer.write(.{ .struct_value = &values });
    }
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var received: [8]u32 = undefined;
    var count: usize = 0;
    while (count < received.len) {
        var data = (try reader.take(allocator)) orelse break;
        defer data.deinit();
        received[count] = @intCast(data.field("value").?.uint);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u32, 150), received[0]);
    try std.testing.expectEqual(@as(u32, 250), received[1]);

    try cft.setExpressionParameters(&.{"200"});
    const updated = reader.local.contentFilter() orelse return error.MissingFilter;
    try std.testing.expectEqualStrings("200", updated.expression_parameters[0]);

    for ([_]u32{ 150, 250, 350 }) |value| {
        const values = [_]ddsz.DynamicValue{
            .{ .uint = value },
            .{ .string = "ok" },
        };
        try writer.write(.{ .struct_value = &values });
    }
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    count = 0;
    while (count < received.len) {
        var data = (try reader.take(allocator)) orelse break;
        defer data.deinit();
        received[count] = @intCast(data.field("value").?.uint);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u32, 250), received[0]);
    try std.testing.expectEqual(@as(u32, 350), received[1]);
}

test "dynamic instance iteration" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("DynKeyIter", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type, .key = true },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 226,
        .name = "dynamic-iter-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 226,
        .name = "dynamic-iter-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-iter", "DynKeyIter", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-iter", "DynKeyIter", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    for ([_]u32{ 1, 2 }) |id| {
        const values = [_]ddsz.DynamicValue{
            .{ .uint = id },
            .{ .uint = id * 10 },
        };
        try writer.write(.{ .struct_value = &values });
    }
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var first = (try reader.takeNextInstance(allocator, null)) orelse return error.Timeout;
    defer first.deinit();
    var second = (try reader.takeNextInstance(allocator, first.instance_handle)) orelse return error.Timeout;
    defer second.deinit();
    try std.testing.expect(!std.mem.eql(u8, &first.instance_handle, &second.instance_handle));
    const first_id = first.field("id").?.uint;
    const second_id = second.field("id").?.uint;
    try std.testing.expect((first_id == 1 and second_id == 2) or (first_id == 2 and second_id == 1));

    const extra_values = [_]ddsz.DynamicValue{
        .{ .uint = 3 },
        .{ .uint = 30 },
    };
    try writer.write(.{ .struct_value = &extra_values });
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);
    var reread = (try reader.readNextInstance(allocator, null)) orelse return error.Timeout;
    defer reread.deinit();
    try std.testing.expectEqual(@as(u64, 3), reread.field("id").?.uint);
}

test "dynamic writer filters for remote content-filtered readers" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("DynWriterFilter", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 225,
        .name = "dynamic-writer-filter",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 225,
        .name = "dynamic-writer-filter-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-writer-filter", "DynWriterFilter", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();

    const topic = try p2.createTopic("ddsz/dyn-writer-filter", "DynWriterFilter", .{});
    const cft = try p2.createContentFilteredTopic(
        "ddsz/dyn-writer-filter-cft",
        topic,
        "value > 5",
        &.{},
    );
    const reader = try p2.createReaderOnContentFilteredTopic(cft, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    var reader_alive = true;
    defer if (reader_alive) p2.destroyReader(reader);

    try pumpUntilMatched(writer.local, reader, &p1, &p2, 3000);
    try pump(&p1, &p2, types.monotonicNanos() + 200 * std.time.ns_per_ms);

    for ([_]u32{ 10, 1 }) |value| {
        const values = [_]ddsz.DynamicValue{.{ .uint = value }};
        try writer.write(.{ .struct_value = &values });
    }
    try pump(&p1, &p2, types.monotonicNanos() + 400 * std.time.ns_per_ms);

    var count: usize = 0;
    var last: u32 = 0;
    while (true) {
        const sample = reader.take(allocator) orelse break;
        defer allocator.free(sample.payload);
        count += 1;
        last = try decodePayload(allocator, sample.payload);
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 10), last);

    reader_alive = false;
    p2.destroyReader(reader);
}

test "default QoS setters affect created entities" {
    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 224,
        .name = "default-qos",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();

    var topic_qos = ddsz.TopicQos{};
    topic_qos.topic_data = "default-topic-data";
    topic_qos.history.depth = 7;
    try p.setDefaultTopicQos(topic_qos);
    try std.testing.expectEqualStrings("default-topic-data", p.getDefaultTopicQos().topic_data);
    const topic = try p.createTopicDefault("ddsz/default-qos", "DefaultSample");
    defer p.deleteTopic(topic) catch {};
    try std.testing.expectEqualStrings("default-topic-data", topic.getQos().topic_data);
    try std.testing.expectEqual(@as(i32, 7), topic.getQos().history.depth);

    const publisher = try p.createPublisher(.{});
    defer p.deletePublisher(publisher) catch {};
    var writer_qos = ddsz.dds.qos.WriterQos{};
    writer_qos.partition = "writer-partition";
    writer_qos.history.depth = 11;
    try publisher.setDefaultDataWriterQos(writer_qos);
    try std.testing.expectEqualStrings("writer-partition", publisher.getDefaultDataWriterQos().partition);
    const writer = try publisher.createDataWriterDefault("ddsz/default-qos", "DefaultSample");
    try std.testing.expectEqualStrings("writer-partition", writer.getQos().partition);
    try std.testing.expectEqual(@as(i32, 11), writer.getQos().history.depth);
    publisher.deleteDataWriter(writer);

    const subscriber = try p.createSubscriber(.{});
    defer p.deleteSubscriber(subscriber) catch {};
    var reader_qos = ddsz.dds.qos.ReaderQos{};
    reader_qos.partition = "reader-partition";
    reader_qos.history.depth = 13;
    try subscriber.setDefaultDataReaderQos(reader_qos);
    try std.testing.expectEqualStrings("reader-partition", subscriber.getDefaultDataReaderQos().partition);
    const reader = try subscriber.createDataReaderDefault("ddsz/default-qos", "DefaultSample");
    try std.testing.expectEqualStrings("reader-partition", reader.getQos().partition);
    try std.testing.expectEqual(@as(i32, 13), reader.getQos().history.depth);
    subscriber.deleteDataReader(reader);
}

test "dynamic types advertise XTypes TypeInformation" {
    const allocator = std.testing.allocator;
    var builder_a = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_a.deinit();
    const type_a = try builder_a.structType("DynStrict", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    var builder_b = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_b.deinit();
    const type_b = try builder_b.structType("DynStrict", &.{
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint64_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 223,
        .name = "dynamic-typeinfo-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 223,
        .name = "dynamic-typeinfo-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const strict_qos = ddsz.dds.qos.TypeConsistency{ .kind = .disallow_type_coercion };
    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-strict", "DynStrict", type_a, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var mismatched = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-strict", "DynStrict", type_b, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer mismatched.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.local.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), mismatched.local.matchedCount());
    try std.testing.expect(p2.knownTypeCount() > 0);

    var matching = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-strict", "DynStrict", type_a, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer matching.deinit();
    try pumpUntilMatched(writer.local, matching.local, &p1, &p2, 3000);
}

test "dynamic nested types use TypeInformation for strict matching" {
    const allocator = std.testing.allocator;
    var builder_a = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_a.deinit();
    const inner_a = try builder_a.structType("DynNestedInner", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    const outer_a = try builder_a.structType("DynNested", &.{
        .{ .name = "inner", .type = inner_a },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    var builder_b = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_b.deinit();
    const inner_b = try builder_b.structType("DynNestedInner", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint64_type },
    });
    const outer_b = try builder_b.structType("DynNested", &.{
        .{ .name = "inner", .type = inner_b },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 222,
        .name = "dynamic-nested-typeinfo-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 222,
        .name = "dynamic-nested-typeinfo-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const strict_qos = ddsz.dds.qos.TypeConsistency{ .kind = .disallow_type_coercion };
    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-nested-strict", "DynNested", outer_a, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var mismatched = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-nested-strict", "DynNested", outer_b, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer mismatched.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.local.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), mismatched.local.matchedCount());

    var matching = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-nested-strict", "DynNested", outer_a, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer matching.deinit();
    try pumpUntilMatched(writer.local, matching.local, &p1, &p2, 3000);
}

test "dynamic enums use TypeInformation for strict matching" {
    const allocator = std.testing.allocator;
    var builder_a = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_a.deinit();
    const color_a = try builder_a.enumType("DynStrictColor", &.{
        .{ .name = "RED", .value = 0 },
        .{ .name = "GREEN", .value = 1 },
    });
    const sample_a = try builder_a.structType("DynEnumStrict", &.{
        .{ .name = "color", .type = color_a },
    });
    var builder_b = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_b.deinit();
    const color_b = try builder_b.enumType("DynStrictColor", &.{
        .{ .name = "RED", .value = 0 },
        .{ .name = "GREEN", .value = 1 },
        .{ .name = "BLUE", .value = 2 },
    });
    const sample_b = try builder_b.structType("DynEnumStrict", &.{
        .{ .name = "color", .type = color_b },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 221,
        .name = "dynamic-enum-strict-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 221,
        .name = "dynamic-enum-strict-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const strict_qos = ddsz.dds.qos.TypeConsistency{ .kind = .disallow_type_coercion };
    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-enum-strict", "DynEnumStrict", sample_a, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var mismatched = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-enum-strict", "DynEnumStrict", sample_b, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer mismatched.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.local.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), mismatched.local.matchedCount());

    var matching = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-enum-strict", "DynEnumStrict", sample_a, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer matching.deinit();
    try pumpUntilMatched(writer.local, matching.local, &p1, &p2, 3000);
}

test "dynamic collections use TypeInformation for strict matching" {
    const allocator = std.testing.allocator;
    var builder_a = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_a.deinit();
    const seq_a = try builder_a.sequenceType(&ddsz.dds.dynamic_data.uint32_type, 10);
    const sample_a = try builder_a.structType("DynCollectionStrict", &.{
        .{ .name = "values", .type = seq_a },
    });
    var builder_b = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_b.deinit();
    const seq_b = try builder_b.sequenceType(&ddsz.dds.dynamic_data.uint32_type, 20);
    const sample_b = try builder_b.structType("DynCollectionStrict", &.{
        .{ .name = "values", .type = seq_b },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 219,
        .name = "dynamic-collection-strict-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 219,
        .name = "dynamic-collection-strict-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const strict_qos = ddsz.dds.qos.TypeConsistency{ .kind = .disallow_type_coercion };
    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-collection-strict", "DynCollectionStrict", sample_a, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var mismatched = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-collection-strict", "DynCollectionStrict", sample_b, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer mismatched.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.local.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), mismatched.local.matchedCount());

    var matching = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-collection-strict", "DynCollectionStrict", sample_a, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer matching.deinit();
    try pumpUntilMatched(writer.local, matching.local, &p1, &p2, 3000);
}

test "dynamic unions use TypeInformation for strict matching" {
    const allocator = std.testing.allocator;
    var builder_a = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_a.deinit();
    const color_a = try builder_a.enumType("DynUnionColor", &.{
        .{ .name = "RED", .value = 0 },
        .{ .name = "GREEN", .value = 1 },
    });
    const union_a = try builder_a.unionType("DynUnionStrict", color_a, &.{
        .{ .labels = &.{0}, .member = .{ .name = "RED", .type = &ddsz.dds.dynamic_data.uint32_type } },
        .{ .labels = &.{1}, .member = .{ .name = "GREEN", .type = &ddsz.dds.dynamic_data.string_type } },
    }, null);
    const sample_a = try builder_a.structType("DynUnionSample", &.{
        .{ .name = "variant", .type = union_a },
    });
    var builder_b = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder_b.deinit();
    const color_b = try builder_b.enumType("DynUnionColor", &.{
        .{ .name = "RED", .value = 0 },
        .{ .name = "GREEN", .value = 1 },
        .{ .name = "BLUE", .value = 2 },
    });
    const union_b = try builder_b.unionType("DynUnionStrict", color_b, &.{
        .{ .labels = &.{0}, .member = .{ .name = "RED", .type = &ddsz.dds.dynamic_data.uint32_type } },
        .{ .labels = &.{1}, .member = .{ .name = "GREEN", .type = &ddsz.dds.dynamic_data.string_type } },
        .{ .labels = &.{2}, .member = .{ .name = "BLUE", .type = &ddsz.dds.dynamic_data.uint32_type } },
    }, null);
    const sample_b = try builder_b.structType("DynUnionSample", &.{
        .{ .name = "variant", .type = union_b },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 218,
        .name = "dynamic-union-strict-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 218,
        .name = "dynamic-union-strict-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const strict_qos = ddsz.dds.qos.TypeConsistency{ .kind = .disallow_type_coercion };
    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-union-strict", "DynUnionSample", sample_a, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var mismatched = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-union-strict", "DynUnionSample", sample_b, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer mismatched.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), writer.local.matchedCount());
    try std.testing.expectEqual(@as(usize, 0), mismatched.local.matchedCount());

    var matching = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-union-strict", "DynUnionSample", sample_a, .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .type_consistency = strict_qos,
        },
    });
    defer matching.deinit();
    try pumpUntilMatched(writer.local, matching.local, &p1, &p2, 3000);
}

test "find topic wait and entity creation" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 217,
        .name = "find-topic-peer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 217,
        .name = "find-topic-local",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/find-wait", "FindSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 4 },
        },
    });
    defer p1.destroyWriter(writer);
    try std.testing.expect(writer.getParticipant() == &p1);

    const found = (try p2.findTopicWait(std.testing.allocator, "ddsz/find-wait", 3000)) orelse return error.Timeout;
    defer {
        std.testing.allocator.free(found.name);
        std.testing.allocator.free(found.type_name);
        if (found.topic_data.len != 0) std.testing.allocator.free(found.topic_data);
    }
    try std.testing.expectEqualStrings("ddsz/find-wait", found.name);
    try std.testing.expectEqualStrings("FindSample", found.type_name);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, found.reliability);
    try std.testing.expectEqual(@as(i32, 4), found.history_depth);

    const topic = (try p2.findTopicEntity("ddsz/find-wait", 3000)) orelse return error.Timeout;
    defer p2.deleteTopic(topic) catch {};
    try std.testing.expectEqualStrings("FindSample", topic.getTypeName());
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, topic.getQos().reliability.kind);
    try std.testing.expectEqual(@as(i32, 4), topic.getQos().history.depth);

    try std.testing.expect((try p2.findTopicWait(std.testing.allocator, "ddsz/missing", 30)) == null);

    const reader = try p2.createReader("ddsz/find-wait", "FindSample", .{});
    defer p2.destroyReader(reader);
    try std.testing.expect(reader.getParticipant() == &p2);
    var condition = reader.createReadCondition(
        ddsz.SampleStateMask.any,
        ddsz.ViewStateMask.any,
        ddsz.InstanceStateMask.any,
    );
    try std.testing.expect(!condition.triggerValue());
}

test "participant contains entity handles" {
    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 216,
        .name = "contains-entity",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();

    const topic = try p.createTopic("ddsz/contains", "ContainsSample", .{});
    const topic_handle = topic.handle;
    try std.testing.expect(p.containsEntity(topic_handle));

    const cft = try p.createContentFilteredTopic("ddsz/contains-filtered", topic, "value > 0", &.{});
    const cft_handle = cft.handle;
    try std.testing.expect(p.containsEntity(cft_handle));

    const publisher = try p.createPublisher(.{});
    const publisher_handle = publisher.handle;
    try std.testing.expect(p.containsEntity(publisher_handle));
    const subscriber = try p.createSubscriber(.{});
    const subscriber_handle = subscriber.handle;
    try std.testing.expect(p.containsEntity(subscriber_handle));

    const writer = try p.createWriter("ddsz/contains", "ContainsSample", .{});
    const writer_handle = writer.guid.toBytes();
    try std.testing.expect(p.containsEntity(writer_handle));
    const reader = try p.createReader("ddsz/contains", "ContainsSample", .{});
    const reader_handle = reader.guid.toBytes();
    try std.testing.expect(p.containsEntity(reader_handle));

    const builtin = p.getBuiltinSubscriber();
    const participant_reader = builtin.participantReader().?;
    try std.testing.expect(p.containsEntity(participant_reader.handle));
    try std.testing.expect(!p.containsEntity([_]u8{0xaa} ** 16));

    p.destroyWriter(writer);
    try std.testing.expect(!p.containsEntity(writer_handle));
    p.destroyReader(reader);
    try std.testing.expect(!p.containsEntity(reader_handle));

    try p.deleteContentFilteredTopic(cft);
    try std.testing.expect(!p.containsEntity(cft_handle));
    try p.deletePublisher(publisher);
    try std.testing.expect(!p.containsEntity(publisher_handle));
    try p.deleteSubscriber(subscriber);
    try std.testing.expect(!p.containsEntity(subscriber_handle));
    try p.deleteTopic(topic);
    try std.testing.expect(!p.containsEntity(topic_handle));
}

test "multitopic joins dynamic source topics" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const left_type = try builder.structType("MtLeft", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "name", .type = &ddsz.dds.dynamic_data.string_type },
    });
    const right_type = try builder.structType("MtRight", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "score", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    const result_type = try builder.structType("MtResult", &.{
        .{ .name = "name", .type = &ddsz.dds.dynamic_data.string_type },
        .{ .name = "score", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 215,
        .name = "multitopic-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 215,
        .name = "multitopic-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var left_writer = try ddsz.DynamicWriter.init(&p1, "ddsz/mt-left", "MtLeft", left_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer left_writer.deinit();
    var right_writer = try ddsz.DynamicWriter.init(&p1, "ddsz/mt-right", "MtRight", right_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer right_writer.deinit();

    const sources = [_]ddsz.MultiTopicSource{
        .{ .topic_name = "ddsz/mt-left", .type_name = "MtLeft", .type = left_type },
        .{ .topic_name = "ddsz/mt-right", .type_name = "MtRight", .type = right_type },
    };
    const mt = try p2.createMultiTopic(
        "ddsz/mt-join",
        "MtResult",
        "SELECT ddsz/mt-left.name, ddsz/mt-right.score FROM ddsz/mt-left, ddsz/mt-right WHERE ddsz/mt-left.id = ddsz/mt-right.id",
        &.{},
        &sources,
        result_type,
    );
    defer p2.deleteMultiTopic(mt) catch {};
    try std.testing.expect(p2.lookupTopicDescription("ddsz/mt-join").?.multi_topic == mt);

    var reader = try p2.createReaderOnMultiTopic(mt, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(left_writer.local, reader.source_readers[0].local, &p1, &p2, 3000);
    try pumpUntilMatched(right_writer.local, reader.source_readers[1].local, &p1, &p2, 3000);

    const left_values = [_]ddsz.DynamicValue{ .{ .uint = 7 }, .{ .string = "alpha" } };
    try left_writer.write(.{ .struct_value = &left_values });
    try std.testing.expect(!reader.waitForData(200));
    if (try reader.take(allocator)) |unexpected| {
        var tmp = unexpected;
        tmp.deinit();
        return error.UnexpectedJoin;
    }

    const right_values = [_]ddsz.DynamicValue{ .{ .uint = 7 }, .{ .uint = 42 } };
    try right_writer.write(.{ .struct_value = &right_values });
    try std.testing.expect(reader.waitForData(2000));
    var joined = (try reader.take(allocator)) orelse return error.Timeout;
    defer joined.deinit();
    try std.testing.expectEqualStrings("alpha", joined.field("name").?.string);
    try std.testing.expectEqual(@as(u64, 42), joined.field("score").?.uint);

    const left_other = [_]ddsz.DynamicValue{ .{ .uint = 8 }, .{ .string = "beta" } };
    try left_writer.write(.{ .struct_value = &left_other });
    try std.testing.expect(!reader.waitForData(200));
    if (try reader.take(allocator)) |unexpected| {
        var tmp = unexpected;
        tmp.deinit();
        return error.UnexpectedJoin;
    }
}

test "participant deinit cleans up live multitopic readers" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const left = try builder.structType("MtCleanupLeft", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    const right = try builder.structType("MtCleanupRight", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    const result = try builder.structType("MtCleanupResult", &.{
        .{ .name = "left_id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "right_id", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    const sources = [_]ddsz.MultiTopicSource{
        .{ .topic_name = "mt/ca", .type_name = "MtCleanupLeft", .type = left },
        .{ .topic_name = "mt/cb", .type_name = "MtCleanupRight", .type = right },
    };
    var p = try ddsz.Participant.init(allocator, .{
        .domain_id = 214,
        .name = "multitopic-cleanup",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();
    const mt = try p.createMultiTopic(
        "mt/cleanup",
        "MtCleanupResult",
        "SELECT mt/ca.id, mt/cb.id FROM mt/ca, mt/cb WHERE mt/ca.id = mt/cb.id",
        &.{},
        &sources,
        result,
    );
    _ = try p.createReaderOnMultiTopic(mt, .{});
}

test "data tags propagate through endpoint discovery" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 205,
        .name = "tags-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 205,
        .name = "tags-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);

    const classification = ddsz.dds.data_tags.Tag{ .name = "classification", .value = "secret" };
    const region = ddsz.dds.data_tags.Tag{ .name = "region", .value = "eu" };
    const writer = try p1.createWriter("ddsz/tagged/data", "TestSample", .{
        .qos = .{ .data_tags = &.{ classification, region } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/tagged/data", "TestSample", .{
        .qos = .{ .data_tags = &.{classification} },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    // The remote writer's tags arrive in SEDP and are exposed by the endpoint
    // snapshot API.
    const writer_snapshot = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, writer_snapshot);
    var found_writer = false;
    for (writer_snapshot) |endpoint| {
        if (endpoint.kind != .writer) continue;
        if (!std.mem.eql(u8, endpoint.topic_name, "ddsz/tagged/data")) continue;
        const tags = endpoint.data_tags.slice();
        try std.testing.expectEqual(@as(usize, 2), tags.len);
        try std.testing.expectEqualStrings("classification", tags[0].name);
        try std.testing.expectEqualStrings("secret", tags[0].value);
        try std.testing.expectEqualStrings("region", tags[1].name);
        try std.testing.expectEqualStrings("eu", tags[1].value);
        found_writer = true;
    }
    try std.testing.expect(found_writer);

    const reader_snapshot = try p1.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, reader_snapshot);
    var found_reader = false;
    for (reader_snapshot) |endpoint| {
        if (endpoint.kind != .reader) continue;
        if (!std.mem.eql(u8, endpoint.topic_name, "ddsz/tagged/data")) continue;
        const tags = endpoint.data_tags.slice();
        try std.testing.expectEqual(@as(usize, 1), tags.len);
        try std.testing.expectEqualStrings("classification", tags[0].name);
        try std.testing.expectEqualStrings("secret", tags[0].value);
        found_reader = true;
    }
    try std.testing.expect(found_reader);

    // Data tags are not an RxO policy: matching and delivery still work.
    const payload = try makePayload(std.testing.allocator, 0x7a95);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x7a95), try decodePayload(std.testing.allocator, received.?.payload));
}

test "security: permissions gate endpoint creation by data tags" {
    const governance = allowUnauthenticatedGovernance(false);
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 206,
        .name = "tags-sec-a",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_a,
            .private_key_der = sec_test_key_a,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
            .permissions = sec_tags_permissions_a,
        },
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 206,
        .name = "tags-sec-b",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = sec_test_leaf_b,
            .private_key_der = sec_test_key_b,
            .ca_der = sec_test_ca,
            .trusted_ca_der = sec_test_ca,
            .governance_xml = governance,
            .permissions = sec_tags_permissions_b,
        },
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    const auth_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < auth_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (p1.isAuthenticated(p2.guid_prefix) and p2.isAuthenticated(p1.guid_prefix)) break;
    }
    try std.testing.expect(p1.isAuthenticated(p2.guid_prefix));
    try std.testing.expect(p2.isAuthenticated(p1.guid_prefix));

    const secret = ddsz.dds.data_tags.Tag{ .name = "classification", .value = "secret" };
    const public = ddsz.dds.data_tags.Tag{ .name = "classification", .value = "public" };

    // Tags outside the allow rule are rejected; listed tags are accepted.
    try std.testing.expectError(error.NotAllowedByPermissions, p1.createWriter(
        "ddsz/tagged/data",
        "TestSample",
        .{ .qos = .{ .data_tags = &.{public} } },
    ));
    const writer = try p1.createWriter("ddsz/tagged/data", "TestSample", .{
        .qos = .{ .data_tags = &.{secret} },
    });
    defer p1.destroyWriter(writer);
    // An untagged endpoint is contained in the rule's tag set.
    const untagged = try p1.createWriter("ddsz/tagged/other", "TestSample", .{});
    p1.destroyWriter(untagged);

    try std.testing.expectError(error.NotAllowedByPermissions, p2.createReader(
        "ddsz/tagged/data",
        "TestSample",
        .{ .qos = .{ .data_tags = &.{public} } },
    ));
    const reader = try p2.createReader("ddsz/tagged/data", "TestSample", .{
        .qos = .{ .data_tags = &.{secret} },
    });
    defer p2.destroyReader(reader);

    // The remote publish permission check evaluates the writer's tags.
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);
    try std.testing.expectEqual(@as(usize, 1), writer.matched.items.len);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    const snapshot = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, snapshot);
    var found = false;
    for (snapshot) |endpoint| {
        if (endpoint.kind != .writer) continue;
        if (!std.mem.eql(u8, endpoint.topic_name, "ddsz/tagged/data")) continue;
        const tags = endpoint.data_tags.slice();
        try std.testing.expectEqual(@as(usize, 1), tags.len);
        try std.testing.expectEqualStrings("classification", tags[0].name);
        try std.testing.expectEqualStrings("secret", tags[0].value);
        found = true;
    }
    try std.testing.expect(found);

    const payload = try makePayload(std.testing.allocator, 0x7a96);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer std.testing.allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x7a96), try decodePayload(std.testing.allocator, received.?.payload));
}

test "recursive typed samples exchange data with SCC type information" {
    const Node = struct { id: u32, children: []const @This() };
    try std.testing.expect(ddsz.dds.xtypes.supported(Node));
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 209,
        .name = "recursive-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 209,
        .name = "recursive-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(Node).init(&p1, "ddsz/recursive", "RecursiveNode", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(Node).init(&p2, "ddsz/recursive", "RecursiveNode", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    const grandchildren = [_]Node{.{ .id = 4, .children = &.{} }};
    const children = [_]Node{
        .{ .id = 2, .children = &.{} },
        .{ .id = 3, .children = &grandchildren },
    };
    try writer.write(.{ .id = 1, .children = &children });

    var received: ?Node = null;
    const recv_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < recv_deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = try reader.takeAlloc(std.testing.allocator);
    }
    try std.testing.expect(received != null);
    defer ddsz.cdr.freeDecoded(Node, &received.?, std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), received.?.id);
    try std.testing.expectEqual(@as(usize, 2), received.?.children.len);
    try std.testing.expectEqual(@as(u32, 2), received.?.children[0].id);
    try std.testing.expectEqual(@as(u32, 3), received.?.children[1].id);
    try std.testing.expectEqual(@as(usize, 1), received.?.children[1].children.len);
    try std.testing.expectEqual(@as(u32, 4), received.?.children[1].children[0].id);
}

test "topic setQos only allows mutable topic data" {
    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 209,
        .name = "topic-setqos",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p.deinit();
    const topic = try p.createTopic("ddsz/topic-setqos", "TypeA", .{});
    defer p.deleteTopic(topic) catch {};

    var new_qos = topic.getQos();
    new_qos.topic_data = "hello";
    try topic.setQos(new_qos);
    try std.testing.expectEqualStrings("hello", topic.getQos().topic_data);

    var bad_qos = topic.getQos();
    bad_qos.durability = .{ .kind = .transient_local };
    try std.testing.expectError(error.ImmutablePolicy, topic.setQos(bad_qos));
    try std.testing.expectEqualStrings("hello", topic.getQos().topic_data);
}

test "waitForData spin phase delivers promptly" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 170,
        .name = "wait-spin-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 170,
        .name = "wait-spin-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .spin_us = 200,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/wait-spin", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/wait-spin", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p2.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(writer.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 0x5a17);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try std.testing.expect(reader.waitForData(2000));
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqual(@as(u32, 0x5a17), try decodePayload(std.testing.allocator, sample.payload));

    // The spin is bounded by the caller's timeout, not just spin_us.
    try std.testing.expect(!reader.waitForData(20));
}

test "typed endpoints advertise the maximum serialized size" {
    const FixedSample = struct { seq: u32, key: u32, baggage: [8]u8 };
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 171,
        .name = "type-size-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 171,
        .name = "type-size-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(FixedSample).init(&p1, "ddsz/type-size", "FixedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(FixedSample).init(&p2, "ddsz/type-size", "FixedSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }

    const snapshot = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, snapshot);
    var found = false;
    for (snapshot) |endpoint| {
        if (endpoint.kind != .writer) continue;
        if (!std.mem.eql(u8, endpoint.topic_name, "ddsz/type-size")) continue;
        // 4 + 4 + 8 payload bytes plus the 4-byte encapsulation header.
        try std.testing.expectEqual(@as(u32, 20), endpoint.type_max_size);
        found = true;
    }
    try std.testing.expect(found);

    // Variable-size types leave the parameter absent (0).
    const VarSample = struct { id: u32, label: ddsz.cdr.Str };
    var var_writer = try ddsz.TypedWriter(VarSample).init(&p1, "ddsz/type-size-var", "VarSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer var_writer.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 300 * std.time.ns_per_ms);
    const var_snapshot = try p2.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, var_snapshot);
    var var_found = false;
    for (var_snapshot) |endpoint| {
        if (endpoint.kind != .writer) continue;
        if (!std.mem.eql(u8, endpoint.topic_name, "ddsz/type-size-var")) continue;
        try std.testing.expectEqual(@as(u32, 0), endpoint.type_max_size);
        var_found = true;
    }
    try std.testing.expect(var_found);
}

test "dynamic endpoints advertise the runtime type max size" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const fixed_type = try builder.structType("DynTypeSizeFixed", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "big", .type = &ddsz.dds.dynamic_data.uint64_type },
    });
    const var_type = try builder.structType("DynTypeSizeVar", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "label", .type = &ddsz.dds.dynamic_data.string_type },
    });

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 174,
        .name = "dyn-type-size-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 174,
        .name = "dyn-type-size-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var fixed_writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-type-size", "DynTypeSizeFixed", fixed_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer fixed_writer.deinit();
    var var_writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-type-size-var", "DynTypeSizeVar", var_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer var_writer.deinit();
    try pump(&p1, &p2, types.monotonicNanos() + 500 * std.time.ns_per_ms);

    const snapshot = try p2.snapshotEndpoints(allocator);
    defer ddsz.Participant.freeEndpointSnapshot(allocator, snapshot);
    var fixed_found = false;
    var var_found = false;
    for (snapshot) |endpoint| {
        if (endpoint.kind != .writer) continue;
        if (std.mem.eql(u8, endpoint.topic_name, "ddsz/dyn-type-size")) {
            // u32 at offset 0, u64 aligned to 8: 16 payload bytes + 4 header.
            try std.testing.expectEqual(@as(u32, 20), endpoint.type_max_size);
            fixed_found = true;
        }
        if (std.mem.eql(u8, endpoint.topic_name, "ddsz/dyn-type-size-var")) {
            try std.testing.expectEqual(@as(u32, 0), endpoint.type_max_size);
            var_found = true;
        }
    }
    try std.testing.expect(fixed_found);
    try std.testing.expect(var_found);
}

test "variable-length key fields survive getKeyValue" {
    const Keyed = struct { name: ddsz.cdr.Str, text: ddsz.cdr.WStr, id: u32 };
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 179,
        .name = "key-var-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 179,
        .name = "key-var-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.KeyedWriter(Keyed, &.{ "name", "text" }).init(&p1, "ddsz/key-var", "KeyedVar", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(Keyed).initWithKeyFields(&p2, "ddsz/key-var", "KeyedVar", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    }, &.{ "name", "text" });
    defer reader.deinit();
    try pumpUntilMatched(writer.local(), reader.local, &p1, &p2, 5000);

    const text = [_]u16{ 0x4F60, 0x597D };
    const sample = Keyed{ .name = .{ .value = "alpha" }, .text = .{ .value = &text }, .id = 5 };
    const handle = try writer.lookupInstance(sample);

    const writer_value = (try writer.getKeyValue(handle)) orelse return error.MissingKey;
    defer ddsz.cdr.freeDecoded(Keyed, &writer_value, std.testing.allocator);
    try std.testing.expectEqualStrings("alpha", writer_value.name.value);
    try std.testing.expectEqualSlices(u16, &text, writer_value.text.value);
    try std.testing.expectEqual(@as(u32, 0), writer_value.id);

    try writer.writeKeyed(sample);
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var reader_value: ?Keyed = null;
    while (types.monotonicNanos() < deadline and reader_value == null) {
        try p1.step(5);
        try p2.step(5);
        reader_value = try reader.getKeyValue(handle);
    }
    try std.testing.expect(reader_value != null);
    defer ddsz.cdr.freeDecoded(Keyed, &reader_value.?, std.testing.allocator);
    try std.testing.expectEqualStrings("alpha", reader_value.?.name.value);
    try std.testing.expectEqualSlices(u16, &text, reader_value.?.text.value);
    try std.testing.expectEqual(@as(u32, 0), reader_value.?.id);
}

test "bulk masked take and read" {
    const allocator = std.testing.allocator;
    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 180,
        .name = "bulk-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 180,
        .name = "bulk-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/bulk", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/bulk", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    for (0..5) |i| {
        const payload = try makePayload(allocator, @intCast(100 + i));
        defer allocator.free(payload);
        try writer.write(payload);
    }
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline and reader.queuedCount() < 5) {
        try p1.step(5);
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 5), reader.queuedCount());

    const any_view = ddsz.dds.waitset.ViewStateMask.any;
    const any_instance = ddsz.dds.waitset.InstanceStateMask.any;
    const not_read = ddsz.dds.waitset.SampleStateMask.not_read;
    const read_state = ddsz.dds.waitset.SampleStateMask.read;

    const first = try reader.takeMany(allocator, 2, not_read, any_view, any_instance);
    defer ddsz.dds.participant.LocalReader.freeSamples(allocator, first);
    try std.testing.expectEqual(@as(usize, 2), first.len);
    try std.testing.expectEqual(@as(u32, 100), try decodePayload(allocator, first[0].payload));
    try std.testing.expectEqual(@as(u32, 101), try decodePayload(allocator, first[1].payload));
    try std.testing.expectEqual(@as(usize, 3), reader.queuedCount());

    const unread = try reader.readMany(allocator, 10, not_read, any_view, any_instance);
    defer ddsz.dds.participant.LocalReader.freeSamples(allocator, unread);
    try std.testing.expectEqual(@as(usize, 3), unread.len);
    for (unread, 0..) |sample, index| {
        try std.testing.expectEqual(@as(u32, @intCast(102 + index)), try decodePayload(allocator, sample.payload));
        try std.testing.expectEqual(ddsz.SampleState.not_read, sample.sample_state);
    }
    // readMany does not remove samples.
    try std.testing.expectEqual(@as(usize, 3), reader.queuedCount());

    const now_read = try reader.takeMany(allocator, 10, read_state, any_view, any_instance);
    defer ddsz.dds.participant.LocalReader.freeSamples(allocator, now_read);
    try std.testing.expectEqual(@as(usize, 3), now_read.len);
    for (now_read) |sample| {
        try std.testing.expectEqual(ddsz.SampleState.read, sample.sample_state);
    }
    try std.testing.expectEqual(@as(usize, 0), reader.queuedCount());

    const empty = try reader.takeMany(allocator, 10, not_read, any_view, any_instance);
    defer ddsz.dds.participant.LocalReader.freeSamples(allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "reliable writer paces to the unacknowledged byte window" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 135,
        .name = "window-writer",
        .participant_id = 60,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .max_inflight_bytes = 1024,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 135,
        .name = "window-reader",
        .participant_id = 61,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    defer p1.stop();
    try p2.start();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/window", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_all } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/window", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_all },
            .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
        },
    });
    defer p2.destroyReader(reader);
    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(writer.matchedCount() > 0);
    try std.testing.expect(reader.matchedCount() > 0);

    // The window admits four 256-byte samples. The fifth write blocks until
    // the reader acknowledges, so this also proves the writer resumes.
    var payload: [256]u8 = [_]u8{0x5a} ** 256;
    var index: usize = 0;
    while (index < 16) : (index += 1) try writer.write(&payload);
    try std.testing.expect(try writer.waitForAcknowledgments(3000));

    p1.mutex.lock();
    const inflight = writer.inflight_bytes;
    p1.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), inflight);
}

test "waitForAcknowledgments prompts the reader instead of waiting for a periodic heartbeat" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 183,
        .name = "ack-prompt-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 183,
        .name = "ack-prompt-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .spin_us = 200,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/ack-prompt", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/ack-prompt", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    defer p2.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(writer.matched.items.len > 0 and reader.matchedCount() > 0);

    const payload = try makePayload(std.testing.allocator, 0xac5);
    defer std.testing.allocator.free(payload);

    // The first sample is acknowledged as soon as the reader processes it.
    try writer.write(payload);
    try std.testing.expect(try writer.waitForAcknowledgments(2000));

    // The reader rate-limits positive ACKs to 1 ms and only re-evaluates on
    // DATA or a heartbeat. Without the prompt the writer would wait for the
    // 100 ms periodic heartbeat; assert a bound well below that.
    try writer.write(payload);
    const t0 = types.monotonicNanos();
    try std.testing.expect(try writer.waitForAcknowledgments(2000));
    const waited_ns = types.monotonicNanos() - t0;
    try std.testing.expect(waited_ns < 50 * std.time.ns_per_ms);
}

test "multi-interface SPDP advertises every address and discovers through the extra one" {
    const domain: u32 = 187;
    const p1_ports = try (ddsz.transport.Ports{ .domain_id = domain, .participant_id = 40 }).resolve();
    const p2_ports = try (ddsz.transport.Ports{ .domain_id = domain, .participant_id = 41 }).resolve();
    const p1_initial = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = p2_ports.unicast_metatraffic,
    }};
    const p2_initial = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 2 },
        .port = p1_ports.unicast_metatraffic,
    }};
    const extra_ips = [_][4]u8{.{ 127, 0, 0, 2 }};
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "multi-if-writer",
        .participant_id = 40,
        .interface_ip = .{ 127, 0, 0, 1 },
        .interface_ips = &extra_ips,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .initial_peers = &p1_initial,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "multi-if-reader",
        .participant_id = 41,
        .interface_ip = .{ 127, 0, 0, 1 },
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .initial_peers = &p2_initial,
    });
    defer p2.deinit();

    // p2 was seeded with 127.0.0.2, so discovery proves the wildcard-bound
    // sockets receive on the extra interface address.
    try pumpUntilDiscovered(&p1, &p2, 3000);
    const peer = p2.findParticipant(p1.guidPrefix()) orelse return error.DiscoveryTimeout;
    try std.testing.expectEqual(@as(usize, 2), peer.metatraffic_unicast_all_count);
    try std.testing.expectEqual(@as(usize, 2), peer.default_unicast_all_count);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &peer.metatraffic_unicast_all[0].ip4().?);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 2 }, &peer.metatraffic_unicast_all[1].ip4().?);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &peer.default_unicast_all[0].ip4().?);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 2 }, &peer.default_unicast_all[1].ip4().?);

    const writer = try p1.createWriter("ddsz/multi-if", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/multi-if", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    const payload = try makePayload(std.testing.allocator, 0x4d49);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    var received = false;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (reader.queuedCount() != 0) {
            received = true;
            break;
        }
    }
    try std.testing.expect(received);
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

fn readProcFile(path: [*:0]const u8, out: []u8) ![]const u8 {
    const rc = std.os.linux.open(path, .{ .CLOEXEC = true }, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.FileNotFound;
    const fd: i32 = @intCast(rc);
    defer _ = std.os.linux.close(fd);
    var total: usize = 0;
    while (total < out.len) {
        const n = std.os.linux.read(fd, out[total..].ptr, out.len - total);
        if (std.os.linux.errno(n) != .SUCCESS) break;
        const got: usize = @intCast(n);
        if (got == 0) break;
        total += got;
    }
    return out[0..total];
}

fn parseIpv4(text: []const u8) ?[4]u8 {
    var parts: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 4) return null;
        parts[i] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (i != 4) return null;
    return parts;
}

/// Up to two non-loopback local IPv4 addresses, read from the kernel routing
/// table. Returns null when fewer than two are assigned.
fn secondaryLocalIpv4() ?[2][4]u8 {
    var buf: [64 * 1024]u8 = undefined;
    const data = readProcFile("/proc/net/fib_trie", &buf) catch return null;
    var found = [_][4]u8{ undefined, undefined };
    var count: usize = 0;
    var candidate: ?[4]u8 = null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "|-- ")) {
            candidate = parseIpv4(trimmed[4..]);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/32 host LOCAL")) {
            if (candidate) |ip| {
                const loopback = ip[0] == 127;
                const unspecified = ip[0] == 0 and ip[1] == 0 and ip[2] == 0 and ip[3] == 0;
                if (!loopback and !unspecified) {
                    var duplicate = false;
                    for (found[0..count]) |seen| {
                        if (std.mem.eql(u8, &seen, &ip)) {
                            duplicate = true;
                            break;
                        }
                    }
                    if (!duplicate and count < found.len) {
                        found[count] = ip;
                        count += 1;
                    }
                }
            }
            candidate = null;
        }
    }
    if (count < 2) return null;
    return found;
}

test "multi-interface multicast discovery and data on two local interfaces" {
    const ips = secondaryLocalIpv4() orelse return error.SkipZigTest;
    const domain: u32 = 188;
    const extra_ips = [_][4]u8{ips[1]};
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "multi-mc-writer",
        .participant_id = 42,
        .interface_ip = ips[0],
        .interface_ips = &extra_ips,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "multi-mc-reader",
        .participant_id = 43,
        .interface_ip = ips[1],
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    // p2 only joined the multicast group on ips[1]; it can only discover p1
    // if the announcement was sent out that interface.
    try pumpUntilDiscovered(&p1, &p2, 5000);
    const peer = p2.findParticipant(p1.guidPrefix()) orelse return error.DiscoveryTimeout;
    try std.testing.expectEqual(@as(usize, 2), peer.metatraffic_unicast_all_count);
    try std.testing.expectEqualSlices(u8, &ips[0], &peer.metatraffic_unicast_all[0].ip4().?);
    try std.testing.expectEqualSlices(u8, &ips[1], &peer.metatraffic_unicast_all[1].ip4().?);

    const writer = try p1.createWriter("ddsz/multi-mc", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/multi-mc", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    const payload = try makePayload(std.testing.allocator, 0x4d43);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    var received = false;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (reader.queuedCount() != 0) {
            received = true;
            break;
        }
    }
    try std.testing.expect(received);
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

test "persistent writer restores history and sequence numbers across a restart" {
    const domain: u32 = 189;
    var dir_buf: [128]u8 = undefined;
    var seed: [8]u8 = undefined;
    _ = std.os.linux.getrandom(&seed, seed.len, 0);
    const dir = try std.fmt.bufPrint(
        &dir_buf,
        "/tmp/ddsz-restart-{d}-{x}",
        .{ std.os.linux.getpid(), std.mem.readInt(u64, &seed, .little) },
    );
    const prefix = types.GuidPrefix{ .bytes = .{ 0x77, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 } };
    const writer_qos = ddsz.dds.qos.WriterQos{
        .reliability = .{ .kind = .reliable },
        .durability = .{ .kind = .persistent },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };

    var first = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "persist-writer",
        .guid_prefix = prefix,
        .persistence_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    const writer = try first.createWriter("ddsz/persist", "TestSample", .{ .qos = writer_qos });
    const persisted_guid = writer.guid;
    var payloads: [3][]u8 = undefined;
    for (&payloads, 0..) |*payload, i| {
        payload.* = try makePayload(std.testing.allocator, @intCast(0x7000 + i));
        try writer.write(payload.*);
    }
    defer for (payloads) |payload| std.testing.allocator.free(payload);
    first.deinit();

    var path_buf: [256]u8 = undefined;
    const log_path = ddsz.dds.persistence.writePath(&path_buf, dir, persisted_guid).?;
    defer _ = std.os.linux.unlink(@ptrCast(&path_buf));
    defer _ = std.os.linux.rmdir(@ptrCast(&dir_buf));

    // Recreate the same participant identity: the writer GUID (and therefore
    // the log file) must be identical.
    var second = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "persist-writer",
        .guid_prefix = prefix,
        .persistence_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer second.deinit();
    const restored = try second.createWriter("ddsz/persist", "TestSample", .{ .qos = writer_qos });
    try std.testing.expect(restored.guid.eql(persisted_guid));
    try std.testing.expectEqual(@as(usize, 3), restored.historySlice().len);
    try std.testing.expectEqual(@as(i64, 4), restored.next_sn);

    var late = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "persist-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer late.deinit();
    const reader = try late.createReader("ddsz/persist", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer late.destroyReader(reader);
    try pumpUntilMatched(restored, reader, &second, &late, 5000);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (reader.queuedCount() < 3 and types.monotonicNanos() < deadline) {
        try second.step(5);
        try late.step(5);
    }
    try std.testing.expectEqual(@as(usize, 3), reader.queuedCount());
    for (payloads, 0..) |payload, i| {
        const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqualSlices(u8, payload, sample.payload);
        try std.testing.expectEqual(@as(i64, @intCast(i + 1)), sample.sn.toI64());
    }

    // New writes continue from the restored sequence number.
    const extra = try makePayload(std.testing.allocator, 0x7abc);
    defer std.testing.allocator.free(extra);
    try restored.write(extra);
    const extra_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var extra_sample: ?ddsz.dds.participant.ReceivedSample = null;
    while (extra_sample == null and types.monotonicNanos() < extra_deadline) {
        try second.step(5);
        try late.step(5);
        extra_sample = reader.take(std.testing.allocator);
    }
    const sample = extra_sample orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, extra, sample.payload);
    try std.testing.expectEqual(@as(i64, 4), sample.sn.toI64());
    _ = log_path;
}

test "app-thread data polling receives user datagrams without the event thread" {
    try @import("reader/application_poll.zig").withoutEventThread(makePayload);
}

test "app-thread polling defers listener callbacks to the event thread" {
    try @import("reader/application_poll.zig").callbacks(makePayload, .waiting);
}

test "application polling nonblocking take keeps callbacks on the event thread" {
    try @import("reader/application_poll.zig").callbacks(makePayload, .nonblocking);
}

test "per-status getters report and clear changes" {
    const domain: u32 = 192;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "status-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "status-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    const writer = try p1.createWriter("ddsz/status", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/status", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    const matched_bit = ddsz.dds.status.bit(.subscription_matched);
    try std.testing.expect((reader.statusChanges() & matched_bit) != 0);
    const reader_matched = reader.getSubscriptionMatchedStatus();
    try std.testing.expectEqual(@as(u64, 1), reader_matched.current_count);
    try std.testing.expectEqual(@as(u64, 1), reader_matched.total_count);
    try std.testing.expectEqual(@as(i64, 1), reader_matched.current_count_change);
    try std.testing.expectEqual(@as(u32, 0), reader.statusChanges() & matched_bit);
    const reader_matched_again = reader.getSubscriptionMatchedStatus();
    try std.testing.expectEqual(@as(i64, 0), reader_matched_again.current_count_change);

    const writer_matched = writer.getPublicationMatchedStatus();
    try std.testing.expectEqual(@as(u64, 1), writer_matched.current_count);
    try std.testing.expectEqual(@as(i64, 0), writer.getPublicationMatchedStatus().current_count_change);

    const payload = try makePayload(std.testing.allocator, 0x5354);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);
    try writer.write(payload);
    const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (reader.queuedCount() < 2 and types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
    }
    const reader_cache = reader.getDataReaderCacheStatus();
    try std.testing.expectEqual(@as(u64, 2), reader_cache.sample_count);
    try std.testing.expect(reader_cache.sample_count_peak >= 2);
    const writer_cache = writer.getDataWriterCacheStatus();
    try std.testing.expectEqual(@as(u64, 2), writer_cache.sample_count);
    try std.testing.expect(writer_cache.sample_count_peak >= 2);
    try std.testing.expectEqual(@as(u64, 0), reader.getSampleLostStatus().total_count);
    try std.testing.expectEqual(@as(u64, 0), reader.getSampleRejectedStatus().total_count);
    try std.testing.expectEqual(@as(u64, 0), reader.getRequestedIncompatibleQosStatus().total_count);
    try std.testing.expectEqual(@as(u64, 0), writer.getOfferedIncompatibleQosStatus().total_count);
    try std.testing.expectEqual(@as(u64, 0), writer.getLivelinessLostStatus().total_count);
    try std.testing.expectEqual(@as(u64, 0), reader.getLivelinessChangedStatus().not_alive_count);
}

test "dynamic query condition filters read and take" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const dyn_type = try builder.structType("DynQuery", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "value", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    const domain: u32 = 193;
    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = domain,
        .name = "dyn-query-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = domain,
        .name = "dyn-query-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.DynamicWriter.init(&p1, "ddsz/dyn-query", "DynQuery", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.DynamicReader.init(&p2, "ddsz/dyn-query", "DynQuery", dyn_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    var written: u32 = 0;
    while (written < 5) : (written += 1) {
        const values = [_]ddsz.DynamicValue{
            .{ .uint = written },
            .{ .uint = written + 1 },
        };
        try writer.write(.{ .struct_value = &values });
    }
    const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (reader.local.queuedCount() < 5 and types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 5), reader.local.queuedCount());

    var condition = try ddsz.dds.dynamic_data.QueryCondition.init(&reader, allocator, "value >= 3");
    defer condition.deinit();
    try std.testing.expectEqualStrings("value >= 3", condition.getQueryExpression());
    try std.testing.expectEqual(@as(usize, 0), condition.getQueryParameters().len);
    try std.testing.expectEqual(ddsz.dds.waitset.SampleStateMask.any, condition.getSampleStateMask());

    var read_condition = reader.createReadCondition(
        ddsz.dds.waitset.SampleStateMask.not_read,
        ddsz.dds.waitset.ViewStateMask.any,
        ddsz.dds.waitset.InstanceStateMask.any,
    );
    try std.testing.expectEqual(ddsz.dds.waitset.SampleStateMask.not_read, read_condition.getSampleStateMask());

    // read_w_condition leaves the sample queued.
    var data = (try reader.readWithCondition(allocator, &condition)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u64, 3), data.field("value").?.uint);
    data.deinit();

    // The read marked sample 3 as read; a NOT_READ mask skips it.
    condition.setStateMasks(
        ddsz.dds.waitset.SampleStateMask.not_read,
        ddsz.dds.waitset.ViewStateMask.any,
        ddsz.dds.waitset.InstanceStateMask.any,
    );
    try std.testing.expectEqual(ddsz.dds.waitset.SampleStateMask.not_read, condition.getSampleStateMask());
    data = (try reader.takeWithCondition(allocator, &condition)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u64, 4), data.field("value").?.uint);
    data.deinit();

    condition.setStateMasks(
        ddsz.dds.waitset.SampleStateMask.any,
        ddsz.dds.waitset.ViewStateMask.any,
        ddsz.dds.waitset.InstanceStateMask.any,
    );
    data = (try reader.takeWithCondition(allocator, &condition)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u64, 3), data.field("value").?.uint);
    data.deinit();
    data = (try reader.takeWithCondition(allocator, &condition)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u64, 5), data.field("value").?.uint);
    data.deinit();
    try std.testing.expect((try reader.takeWithCondition(allocator, &condition)) == null);

    // Parameter getters and set_query_parameters update the compiled
    // predicate in place.
    var parameterized = try ddsz.dds.dynamic_data.QueryCondition.initWithParams(&reader, allocator, "value >= %0", &.{"3"});
    defer parameterized.deinit();
    try std.testing.expectEqualStrings("value >= %0", parameterized.getQueryExpression());
    try std.testing.expectEqualStrings("3", parameterized.getQueryParameters()[0]);
    try std.testing.expect((try reader.readWithCondition(allocator, &parameterized)) == null);
    try parameterized.setQueryParameters(&.{"2"});
    try std.testing.expectEqualStrings("2", parameterized.getQueryParameters()[0]);
    var matched = (try reader.readWithCondition(allocator, &parameterized)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u64, 2), matched.field("value").?.uint);
    matched.deinit();

    // The two non-matching samples remain available without the condition.
    var remaining: usize = 0;
    while (try reader.take(allocator)) |sample_value| {
        var sample = sample_value;
        defer sample.deinit();
        const value = sample.field("value").?.uint;
        try std.testing.expect(value == 1 or value == 2);
        remaining += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), remaining);
}

test "multitopic joins three sources" {
    const allocator = std.testing.allocator;
    var builder = ddsz.DynamicTypeBuilder.init(allocator);
    defer builder.deinit();
    const a_type = try builder.structType("Mt3A", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "av", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    const b_type = try builder.structType("Mt3B", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "bv", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    const c_type = try builder.structType("Mt3C", &.{
        .{ .name = "id", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "cv", .type = &ddsz.dds.dynamic_data.uint32_type },
    });
    const result_type = try builder.structType("Mt3Result", &.{
        .{ .name = "av", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "bv", .type = &ddsz.dds.dynamic_data.uint32_type },
        .{ .name = "cv", .type = &ddsz.dds.dynamic_data.uint32_type },
    });

    const domain: u32 = 194;
    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = domain,
        .name = "multitopic3-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = domain,
        .name = "multitopic3-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var a_writer = try ddsz.DynamicWriter.init(&p1, "ddsz/mt3-a", "Mt3A", a_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer a_writer.deinit();
    var b_writer = try ddsz.DynamicWriter.init(&p1, "ddsz/mt3-b", "Mt3B", b_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer b_writer.deinit();
    var c_writer = try ddsz.DynamicWriter.init(&p1, "ddsz/mt3-c", "Mt3C", c_type, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer c_writer.deinit();

    const sources = [_]ddsz.MultiTopicSource{
        .{ .topic_name = "ddsz/mt3-a", .type_name = "Mt3A", .type = a_type },
        .{ .topic_name = "ddsz/mt3-b", .type_name = "Mt3B", .type = b_type },
        .{ .topic_name = "ddsz/mt3-c", .type_name = "Mt3C", .type = c_type },
    };
    const mt = try p2.createMultiTopic(
        "ddsz/mt3-join",
        "Mt3Result",
        "SELECT ddsz/mt3-a.av, ddsz/mt3-b.bv, ddsz/mt3-c.cv FROM ddsz/mt3-a, ddsz/mt3-b, ddsz/mt3-c WHERE ddsz/mt3-a.id = ddsz/mt3-b.id AND ddsz/mt3-a.id = ddsz/mt3-c.id",
        &.{},
        &sources,
        result_type,
    );
    defer p2.deleteMultiTopic(mt) catch {};

    var reader = try p2.createReaderOnMultiTopic(mt, .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(a_writer.local, reader.source_readers[0].local, &p1, &p2, 3000);
    try pumpUntilMatched(b_writer.local, reader.source_readers[1].local, &p1, &p2, 3000);
    try pumpUntilMatched(c_writer.local, reader.source_readers[2].local, &p1, &p2, 3000);

    const a_values = [_]ddsz.DynamicValue{ .{ .uint = 1 }, .{ .uint = 10 } };
    try a_writer.write(.{ .struct_value = &a_values });
    const b_values = [_]ddsz.DynamicValue{ .{ .uint = 1 }, .{ .uint = 20 } };
    try b_writer.write(.{ .struct_value = &b_values });
    // Two of three sources are present: no joined sample yet.
    try std.testing.expect(!reader.waitForData(200));
    if (try reader.take(allocator)) |unexpected| {
        var tmp = unexpected;
        tmp.deinit();
        return error.UnexpectedJoin;
    }

    const c_values = [_]ddsz.DynamicValue{ .{ .uint = 1 }, .{ .uint = 30 } };
    try c_writer.write(.{ .struct_value = &c_values });
    try std.testing.expect(reader.waitForData(2000));
    var joined = (try reader.take(allocator)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u64, 10), joined.field("av").?.uint);
    try std.testing.expectEqual(@as(u64, 20), joined.field("bv").?.uint);
    try std.testing.expectEqual(@as(u64, 30), joined.field("cv").?.uint);
    joined.deinit();

    // Updating one source re-joins with the other latest values.
    const b_updated = [_]ddsz.DynamicValue{ .{ .uint = 1 }, .{ .uint = 21 } };
    try b_writer.write(.{ .struct_value = &b_updated });
    try std.testing.expect(reader.waitForData(2000));
    joined = (try reader.take(allocator)) orelse return error.Timeout;
    try std.testing.expectEqual(@as(u64, 10), joined.field("av").?.uint);
    try std.testing.expectEqual(@as(u64, 21), joined.field("bv").?.uint);
    try std.testing.expectEqual(@as(u64, 30), joined.field("cv").?.uint);
    joined.deinit();

    // A new key that the other sources do not have does not join.
    const a_other = [_]ddsz.DynamicValue{ .{ .uint = 2 }, .{ .uint = 11 } };
    try a_writer.write(.{ .struct_value = &a_other });
    try std.testing.expect(!reader.waitForData(200));
    if (try reader.take(allocator)) |unexpected| {
        var tmp = unexpected;
        tmp.deinit();
        return error.UnexpectedJoin;
    }
}

test "best-effort transient-local writer replays history to a late reader" {
    const domain: u32 = 195;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "best-effort-durable-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    const writer = try p1.createWriter("ddsz/be-durable", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer p1.destroyWriter(writer);
    const payloads = [_][]u8{
        try makePayload(std.testing.allocator, 0xbe01),
        try makePayload(std.testing.allocator, 0xbe02),
    };
    defer for (payloads) |payload| std.testing.allocator.free(payload);
    for (payloads) |payload| try writer.write(payload);

    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "best-effort-durable-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    const reader = try p2.createReader("ddsz/be-durable", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .durability = .{ .kind = .transient_local },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 5000);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (reader.queuedCount() < 2 and types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
    }
    try std.testing.expectEqual(@as(usize, 2), reader.queuedCount());
    for (payloads) |expected| {
        const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqualSlices(u8, expected, sample.payload);
    }
}

test "best-effort durable writer restores persisted history" {
    const domain: u32 = 196;
    var dir_buf: [128]u8 = undefined;
    var seed: [8]u8 = undefined;
    _ = std.os.linux.getrandom(&seed, seed.len, 0);
    const dir = try std.fmt.bufPrint(
        &dir_buf,
        "/tmp/ddsz-be-persist-{d}-{x}",
        .{ std.os.linux.getpid(), std.mem.readInt(u64, &seed, .little) },
    );
    const prefix = types.GuidPrefix{ .bytes = .{ 0x66, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 } };
    const qos = ddsz.dds.qos.WriterQos{
        .reliability = .{ .kind = .best_effort },
        .durability = .{ .kind = .transient },
        .history = .{ .kind = .keep_last, .depth = 8 },
    };
    var first = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "be-persist",
        .guid_prefix = prefix,
        .persistence_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    const writer = try first.createWriter("ddsz/be-persist", "TestSample", .{ .qos = qos });
    const persisted_guid = writer.guid;
    const payloads = [_][]u8{
        try makePayload(std.testing.allocator, 0xbe11),
        try makePayload(std.testing.allocator, 0xbe12),
    };
    defer for (payloads) |payload| std.testing.allocator.free(payload);
    for (payloads) |payload| try writer.write(payload);
    first.deinit();

    var path_buf: [256]u8 = undefined;
    _ = ddsz.dds.persistence.writePath(&path_buf, dir, persisted_guid).?;
    defer _ = std.os.linux.unlink(@ptrCast(&path_buf));
    defer _ = std.os.linux.rmdir(@ptrCast(&dir_buf));

    var second = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "be-persist",
        .guid_prefix = prefix,
        .persistence_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer second.deinit();
    const restored = try second.createWriter("ddsz/be-persist", "TestSample", .{ .qos = qos });
    try std.testing.expect(restored.guid.eql(persisted_guid));
    try std.testing.expectEqual(@as(usize, 2), restored.historySlice().len);
    try std.testing.expectEqual(@as(i64, 3), restored.next_sn);
}

test "discovery server client acknowledges the server PDP writer" {
    const domain: u32 = 198;
    const server_prefix = ddsz.dds.participant.default_discovery_server_prefix;

    // Stand-in for fast-discovery-server. Only the SPDP reliability exchange
    // is exercised, so a bare UDP socket is enough.
    var server = try ddsz.transport.Socket.open(
        .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .{ .nonblocking = true },
    );
    defer server.close();
    var bound: std.os.linux.sockaddr.in = undefined;
    var bound_len: std.os.linux.socklen_t = @sizeOf(std.os.linux.sockaddr.in);
    try std.testing.expectEqual(
        std.os.linux.E.SUCCESS,
        std.os.linux.errno(std.os.linux.getsockname(server.fd, @ptrCast(&bound), &bound_len)),
    );
    const servers = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = std.mem.bigToNative(u16, bound.port),
    }};

    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-ack",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .multicast = false,
        .discovery_servers = &servers,
        .discovery_server_guid_prefix = server_prefix,
    });
    defer p.deinit();

    var buf: [2048]u8 = undefined;
    var src: ddsz.transport.Address = .{};

    // The client announces its SPDP to the server prefix, not to the domain.
    var participant_prefix: ?types.GuidPrefix = null;
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p.step(10);
        const n = (try server.recvFrom(&buf, &src)) orelse continue;
        var msg = ddsz.rtps.wire.Message.parse(buf[0..n]) catch continue;
        var dst_ok = false;
        var saw_spdp = false;
        while (try msg.next()) |sub| {
            switch (sub.kind) {
                .info_dst => {
                    const view = ddsz.rtps.wire.InfoDstView.parse(sub) catch continue;
                    dst_ok = view.guid_prefix.eql(server_prefix);
                },
                .data => {
                    const view = ddsz.rtps.wire.DataView.parse(sub) catch continue;
                    if (view.writer_id.eql(types.EntityId.spdp_writer)) saw_spdp = true;
                },
                else => {},
            }
        }
        if (saw_spdp and dst_ok) {
            participant_prefix = msg.header.guid_prefix;
            break;
        }
    }
    try std.testing.expect(participant_prefix != null);

    const Probe = struct {
        fn wait(
            part: *ddsz.Participant,
            sock: *ddsz.transport.Socket,
            until_ns: i64,
        ) !?ddsz.rtps.wire.AckNackView {
            var local_buf: [2048]u8 = undefined;
            var from: ddsz.transport.Address = .{};
            while (types.monotonicNanos() < until_ns) {
                try part.step(10);
                const n = (try sock.recvFrom(&local_buf, &from)) orelse continue;
                var msg = ddsz.rtps.wire.Message.parse(local_buf[0..n]) catch continue;
                while (try msg.next()) |sub| {
                    if (sub.kind != .acknack) continue;
                    const view = ddsz.rtps.wire.AckNackView.parse(sub) catch continue;
                    if (view.writer_id.eql(types.EntityId.spdp_writer) and
                        view.reader_id.eql(types.EntityId.spdp_reader))
                    {
                        return view;
                    }
                }
            }
            return null;
        }
    };

    // An empty PDP heartbeat must be acknowledged.
    var hb: std.ArrayList(u8) = .empty;
    defer hb.deinit(std.testing.allocator);
    var hb_builder = try ddsz.rtps.wire.Builder.init(std.testing.allocator, &hb, server_prefix, .little);
    try hb_builder.addInfoDst(participant_prefix.?);
    try hb_builder.addHeartbeat(
        types.EntityId.spdp_reader,
        types.EntityId.spdp_writer,
        types.SequenceNumber.fromI64(1),
        types.SequenceNumber.fromI64(0),
        1,
        false,
        false,
    );
    try server.sendTo(src, hb.items);
    var ack = (try Probe.wait(&p, &server, types.monotonicNanos() + 3 * std.time.ns_per_s)) orelse
        return error.Timeout;
    try std.testing.expectEqual(@as(i64, 1), ack.sn_set.base.toI64());
    try std.testing.expectEqual(@as(u32, 0), ack.sn_set.num_bits);

    // The server marks the client's own PDP change irrelevant with a GAP. The
    // reader must advance past it or later PDP changes stay unacknowledged.
    var gap: std.ArrayList(u8) = .empty;
    defer gap.deinit(std.testing.allocator);
    var gap_builder = try ddsz.rtps.wire.Builder.init(std.testing.allocator, &gap, server_prefix, .little);
    try gap_builder.addInfoDst(participant_prefix.?);
    var gap_list = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(2));
    try gap_builder.addGap(
        types.EntityId.spdp_reader,
        types.EntityId.spdp_writer,
        types.SequenceNumber.fromI64(1),
        &gap_list,
    );
    try server.sendTo(src, gap.items);
    ack = (try Probe.wait(&p, &server, types.monotonicNanos() + 3 * std.time.ns_per_s)) orelse
        return error.Timeout;
    try std.testing.expectEqual(@as(i64, 2), ack.sn_set.base.toI64());
    try std.testing.expectEqual(@as(u32, 0), ack.sn_set.num_bits);

    // A newly advertised PDP change that was not delivered must be requested.
    var hb2: std.ArrayList(u8) = .empty;
    defer hb2.deinit(std.testing.allocator);
    var hb2_builder = try ddsz.rtps.wire.Builder.init(std.testing.allocator, &hb2, server_prefix, .little);
    try hb2_builder.addInfoDst(participant_prefix.?);
    try hb2_builder.addHeartbeat(
        types.EntityId.spdp_reader,
        types.EntityId.spdp_writer,
        types.SequenceNumber.fromI64(1),
        types.SequenceNumber.fromI64(2),
        2,
        false,
        false,
    );
    try server.sendTo(src, hb2.items);
    ack = (try Probe.wait(&p, &server, types.monotonicNanos() + 3 * std.time.ns_per_s)) orelse
        return error.Timeout;
    try std.testing.expectEqual(@as(i64, 2), ack.sn_set.base.toI64());
    try std.testing.expect(ack.sn_set.contains(types.SequenceNumber.fromI64(2)));
}

test "discovery server relays endpoint discovery between clients" {
    const domain: u32 = 199;
    var server = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-server",
        .discovery_server_mode = true,
        .metatraffic_port = 0,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server.deinit();
    const servers = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = server.ports.unicast_metatraffic,
    }};

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-publisher",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/ds", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer publisher.destroyWriter(writer);

    var subscriber = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-subscriber",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer subscriber.deinit();
    const reader = try subscriber.createReader("ddsz/ds", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer subscriber.destroyReader(reader);

    // The server relays both participants and then the two endpoints.
    const deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);
    try std.testing.expect(reader.matched.items.len > 0);

    const payloads = [_][]u8{
        try makePayload(std.testing.allocator, 0xd501),
        try makePayload(std.testing.allocator, 0xd502),
    };
    defer for (payloads) |payload| std.testing.allocator.free(payload);
    for (payloads) |payload| try writer.write(payload);

    const data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.queuedCount() < payloads.len and types.monotonicNanos() < data_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
    }
    try std.testing.expectEqual(@as(usize, payloads.len), reader.queuedCount());
    for (payloads) |expected| {
        const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqualSlices(u8, expected, sample.payload);
    }
}

test "multi-server discovery uses per-server prefixes" {
    const domain: u32 = 200;
    const prefix0 = ddsz.dds.participant.discoveryServerPrefixForId(0);
    const prefix1 = ddsz.dds.participant.discoveryServerPrefixForId(1);

    var server0 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-server-0",
        .discovery_server_mode = true,
        .metatraffic_port = 0,
        .guid_prefix = prefix0,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server0.deinit();
    var server1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-server-1",
        .discovery_server_mode = true,
        .metatraffic_port = 0,
        .guid_prefix = prefix1,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server1.deinit();
    try std.testing.expect(!server0.guid_prefix.eql(server1.guid_prefix));

    // The prefix list is omitted: FastDDS derives each server's prefix from
    // its position, so entry 0 is addressed as id 0 and entry 1 as id 1.
    const servers = [_]ddsz.transport.Address{
        .{ .ip = .{ 127, 0, 0, 1 }, .port = server0.ports.unicast_metatraffic },
        .{ .ip = .{ 127, 0, 0, 1 }, .port = server1.ports.unicast_metatraffic },
    };

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-multi-publisher",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/ds-multi", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer publisher.destroyWriter(writer);

    var subscriber = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-multi-subscriber",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer subscriber.deinit();
    const reader = try subscriber.createReader("ddsz/ds-multi", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer subscriber.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try server0.step(2);
        try server1.step(2);
        try publisher.step(2);
        try subscriber.step(2);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);
    try std.testing.expect(reader.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 0x3e01);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.queuedCount() == 0 and types.monotonicNanos() < data_deadline) {
        try server0.step(2);
        try server1.step(2);
        try publisher.step(2);
        try subscriber.step(2);
    }
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

test "discovery server client tolerates a dead server in the list" {
    const domain: u32 = 201;

    // Reserve and release a port so the first list entry has no listener.
    var dead = try ddsz.transport.Socket.open(
        .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .{ .nonblocking = true },
    );
    var bound: std.os.linux.sockaddr.in = undefined;
    var bound_len: std.os.linux.socklen_t = @sizeOf(std.os.linux.sockaddr.in);
    try std.testing.expectEqual(
        std.os.linux.E.SUCCESS,
        std.os.linux.errno(std.os.linux.getsockname(dead.fd, @ptrCast(&bound), &bound_len)),
    );
    const dead_port = std.mem.bigToNative(u16, bound.port);
    dead.close();

    var server = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-live-server",
        .discovery_server_mode = true,
        .metatraffic_port = 0,
        .guid_prefix = ddsz.dds.participant.discoveryServerPrefixForId(1),
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server.deinit();

    // The live server is the second entry, so it is addressed with prefix id
    // 1. The first entry is dead but must not prevent discovery.
    const servers = [_]ddsz.transport.Address{
        .{ .ip = .{ 127, 0, 0, 1 }, .port = dead_port },
        .{ .ip = .{ 127, 0, 0, 1 }, .port = server.ports.unicast_metatraffic },
    };

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-dead-publisher",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/ds-dead", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer publisher.destroyWriter(writer);

    var subscriber = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-dead-subscriber",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer subscriber.deinit();
    const reader = try subscriber.createReader("ddsz/ds-dead", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer subscriber.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);
    try std.testing.expect(reader.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 0x3e02);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.queuedCount() == 0 and types.monotonicNanos() < data_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
    }
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

test "discovery server client accepts an explicit per-server prefix" {
    const domain: u32 = 202;
    // Not part of the FastDDS 44.53.<id>... schema: only the explicit
    // per-server prefix can match this server.
    var custom_prefix = ddsz.dds.participant.default_discovery_server_prefix;
    custom_prefix.bytes[11] = 0x5a;

    var server = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-custom-prefix-server",
        .discovery_server_mode = true,
        .metatraffic_port = 0,
        .guid_prefix = custom_prefix,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server.deinit();

    const servers = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = server.ports.unicast_metatraffic,
    }};
    const prefixes = [_]ddsz.rtps.types.GuidPrefix{custom_prefix};

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-custom-publisher",
        .discovery_servers = &servers,
        .discovery_server_prefixes = &prefixes,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/ds-custom", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer publisher.destroyWriter(writer);

    var subscriber = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-custom-subscriber",
        .discovery_servers = &servers,
        .discovery_server_prefixes = &prefixes,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer subscriber.deinit();
    const reader = try subscriber.createReader("ddsz/ds-custom", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer subscriber.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);
    try std.testing.expect(reader.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 0x3e03);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.queuedCount() == 0 and types.monotonicNanos() < data_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
    }
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

test "matched endpoint data and copy_from_topic_qos" {
    const domain: u32 = 203;
    const MetaSample = struct { id: u32, value: u32 };

    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "meta-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "meta-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    var writer = try ddsz.TypedWriter(MetaSample).init(&p1, "ddsz/meta", "MetaSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
        },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(MetaSample).init(&p2, "ddsz/meta", "MetaSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .transient_local },
        },
    });
    defer reader.deinit();

    const deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(2);
        try p2.step(2);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expect(writer.matchedCount() > 0);
    try std.testing.expect(reader.matchedCount() > 0);

    const subs = try writer.matchedSubscriptions(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, subs);
    try std.testing.expectEqual(@as(usize, 1), subs.len);
    try std.testing.expectEqual(.reader, subs[0].kind);
    try std.testing.expectEqualStrings("ddsz/meta", subs[0].topic_name);
    try std.testing.expectEqualStrings("MetaSample", subs[0].type_name);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, subs[0].reliability);
    try std.testing.expectEqual(ddsz.dds.qos.DurabilityKind.transient_local, subs[0].durability);

    const one = (try writer.getMatchedSubscriptionData(std.testing.allocator, reader.local.guid)) orelse
        return error.Timeout;
    defer ddsz.Participant.freeEndpointInfo(std.testing.allocator, one);
    try std.testing.expect(one.guid.eql(reader.local.guid));

    const stranger = ddsz.Guid.init(p1.guid_prefix, ddsz.EntityId.unknown);
    try std.testing.expect((try writer.getMatchedSubscriptionData(std.testing.allocator, stranger)) == null);

    const pubs = try reader.matchedPublications(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, pubs);
    try std.testing.expectEqual(@as(usize, 1), pubs.len);
    try std.testing.expectEqual(.writer, pubs[0].kind);
    try std.testing.expect(pubs[0].guid.eql(writer.local.guid));

    var topic_qos = ddsz.TopicQos{};
    topic_qos.reliability = .{ .kind = .reliable };
    topic_qos.durability = .{ .kind = .transient_local };
    topic_qos.deadline = types.Duration.fromMillis(250);

    const publisher = try p1.createPublisher(.{});
    defer p1.deletePublisher(publisher) catch {};
    var wq = ddsz.dds.qos.WriterQos{};
    publisher.copyFromTopicQos(&wq, topic_qos);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, wq.reliability.kind);
    try std.testing.expectEqual(ddsz.dds.qos.DurabilityKind.transient_local, wq.durability.kind);
    try std.testing.expectEqual(types.Duration.fromMillis(250).toNanos(), wq.deadline.toNanos());

    const subscriber = try p2.createSubscriber(.{});
    defer p2.deleteSubscriber(subscriber) catch {};
    var rq = ddsz.dds.qos.ReaderQos{};
    subscriber.copyFromTopicQos(&rq, topic_qos);
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, rq.reliability.kind);
    try std.testing.expectEqual(ddsz.dds.qos.DurabilityKind.transient_local, rq.durability.kind);
}

test "discovery server backup restores peers and endpoints" {
    const domain: u32 = 204;
    const path_z = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        "/tmp/ddsz-ds-backup-{d}.bin",
        .{std.os.linux.getpid()},
        0,
    );
    defer {
        _ = std.os.linux.unlink(path_z.ptr);
        std.testing.allocator.free(path_z);
    }
    _ = std.os.linux.unlink(path_z.ptr);
    const path = path_z[0..path_z.len];

    var server = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-backup-server",
        .discovery_server_mode = true,
        .discovery_server_backup_path = path,
        .metatraffic_port = 0,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    const servers = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = server.ports.unicast_metatraffic,
    }};

    var client = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-backup-client",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer client.deinit();
    const writer = try client.createWriter("ddsz/ds-backup", "TestSample", .{});
    defer client.destroyWriter(writer);

    const deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try server.step(2);
        try client.step(2);
        if (server.ds_server.?.endpointCount() > 0 and server.ds_server.?.peerCount() > 1) break;
    }
    try std.testing.expect(server.ds_server.?.peerCount() > 1);
    try std.testing.expect(server.ds_server.?.endpointCount() > 0);
    try server.ds_server.?.save();
    server.deinit();

    var restored = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-backup-restored",
        .discovery_server_mode = true,
        .discovery_server_backup_path = path,
        .metatraffic_port = 0,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer restored.deinit();
    try std.testing.expect(restored.ds_server.?.peerCount() > 1);
    try std.testing.expect(restored.ds_server.?.endpointCount() > 0);
}

test "default publisher and subscriber qos" {
    var p = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 205,
        .name = "default-qos",
    });
    defer p.deinit();

    var publisher_qos = ddsz.PublisherQos{};
    publisher_qos.partition = "alpha";
    publisher_qos.group_data = "pub-group";
    publisher_qos.presentation.access_scope = .topic;
    try p.setDefaultPublisherQos(publisher_qos);

    const got = p.getDefaultPublisherQos();
    try std.testing.expectEqualStrings("alpha", got.partition);
    try std.testing.expectEqualStrings("pub-group", got.group_data);
    try std.testing.expectEqual(ddsz.dds.qos.PresentationScope.topic, got.presentation.access_scope);

    const publisher = try p.createPublisherDefault();
    defer p.deletePublisher(publisher) catch {};
    try std.testing.expectEqualStrings("alpha", publisher.qos.partition);
    try std.testing.expectEqualStrings("pub-group", publisher.qos.group_data);

    // Changing the default after creation must not disturb the existing
    // publisher's owned copy.
    var changed = ddsz.PublisherQos{};
    changed.partition = "beta";
    try p.setDefaultPublisherQos(changed);
    try std.testing.expectEqualStrings("alpha", publisher.qos.partition);
    try std.testing.expectEqualStrings("beta", p.getDefaultPublisherQos().partition);

    var subscriber_qos = ddsz.SubscriberQos{};
    subscriber_qos.partition = "sub-alpha";
    subscriber_qos.group_data = "sub-group";
    try p.setDefaultSubscriberQos(subscriber_qos);
    const subscriber = try p.createSubscriberDefault();
    defer p.deleteSubscriber(subscriber) catch {};
    try std.testing.expectEqualStrings("sub-alpha", subscriber.qos.partition);
    try std.testing.expectEqualStrings("sub-group", subscriber.qos.group_data);
}

test "discovery server peering relays discovery between isolated clients" {
    const domain: u32 = 206;
    const port0: u16 = 33881;
    const port1: u16 = 33882;
    const prefix0 = ddsz.dds.participant.discoveryServerPrefixForId(0);
    const prefix1 = ddsz.dds.participant.discoveryServerPrefixForId(1);

    const server0_peers = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = port1,
    }};
    const server0_peer_prefixes = [_]ddsz.rtps.types.GuidPrefix{prefix1};
    const server1_peers = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = port0,
    }};
    const server1_peer_prefixes = [_]ddsz.rtps.types.GuidPrefix{prefix0};

    var server0 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-peer-server-0",
        .discovery_server_mode = true,
        .metatraffic_port = port0,
        .guid_prefix = prefix0,
        .participant_id = 0,
        .discovery_server_peers = &server0_peers,
        .discovery_server_peer_prefixes = &server0_peer_prefixes,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server0.deinit();
    var server1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-peer-server-1",
        .discovery_server_mode = true,
        .metatraffic_port = port1,
        .guid_prefix = prefix1,
        .participant_id = 1,
        .discovery_server_peers = &server1_peers,
        .discovery_server_peer_prefixes = &server1_peer_prefixes,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server1.deinit();

    const servers0 = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = port0,
    }};
    const servers1 = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = port1,
    }};

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-peer-publisher",
        .discovery_servers = &servers0,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/ds-peer", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer publisher.destroyWriter(writer);

    var subscriber = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-peer-subscriber",
        .discovery_servers = &servers1,
        .discovery_server_guid_prefix = prefix1,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer subscriber.deinit();
    const reader = try subscriber.createReader("ddsz/ds-peer", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer subscriber.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try server0.step(2);
        try server1.step(2);
        try publisher.step(2);
        try subscriber.step(2);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);
    try std.testing.expect(reader.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 0x3e04);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.queuedCount() == 0 and types.monotonicNanos() < data_deadline) {
        try server0.step(2);
        try server1.step(2);
        try publisher.step(2);
        try subscriber.step(2);
    }
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

test "publish mode selects synchronous and asynchronous writer paths" {
    const domain: u32 = 207;
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "publish-mode-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "publish-mode-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try p1.start();
    defer p1.stop();
    try p2.start();
    defer p2.stop();

    const reader_qos = ddsz.dds.qos.ReaderQos{
        .reliability = .{ .kind = .best_effort },
        .history = .{ .kind = .keep_last, .depth = 32 },
        .resource_limits = .{ .max_samples = 1024, .max_instances = 1, .max_samples_per_instance = 1024 },
    };

    const async_writer = try p1.createWriter("ddsz/publish-mode-async", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .publish_mode = .asynchronous,
        },
    });
    defer p1.destroyWriter(async_writer);
    const async_reader = try p2.createReader("ddsz/publish-mode-async", "TestSample", .{ .qos = reader_qos });
    defer p2.destroyReader(async_reader);

    var match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (async_writer.matched.items.len > 0 and async_reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(async_writer.matched.items.len > 0);
    try std.testing.expect(async_reader.matchedCount() > 0);

    // Holding the flush lock keeps the event thread from draining the queue,
    // proving ASYNCHRONOUS_PUBLISH_MODE stages the sample instead of writing
    // it on the calling thread.
    const first = try makePayload(std.testing.allocator, 0xa501);
    defer std.testing.allocator.free(first);
    async_writer.flush_lock.lock();
    try async_writer.write(first);
    try std.testing.expect(async_writer.pending_count.load(.acquire) > 0);
    async_writer.flush_lock.unlock();
    try std.testing.expect(async_reader.waitForData(2000));

    // A burst of asynchronous writes arrives in write order.
    const total: u32 = 16;
    var value: u32 = 0;
    while (value < total) : (value += 1) {
        const payload = try makePayload(std.testing.allocator, 0xa600 + value);
        defer std.testing.allocator.free(payload);
        try async_writer.write(payload);
    }
    var received: u32 = 0;
    const data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < data_deadline and received < total + 1) {
        while (async_reader.take(std.testing.allocator)) |sample| {
            defer std.testing.allocator.free(sample.payload);
            const expected: u32 = if (received == 0) 0xa501 else 0xa600 + received - 1;
            try std.testing.expectEqual(expected, try decodePayload(std.testing.allocator, sample.payload));
            received += 1;
        }
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expectEqual(total + 1, received);

    // SYNCHRONOUS_PUBLISH_MODE bypasses the coalescing queue entirely.
    const sync_writer = try p1.createWriter("ddsz/publish-mode-sync", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .publish_mode = .synchronous,
        },
    });
    defer p1.destroyWriter(sync_writer);
    const sync_reader = try p2.createReader("ddsz/publish-mode-sync", "TestSample", .{ .qos = reader_qos });
    defer p2.destroyReader(sync_reader);

    match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        if (sync_writer.matched.items.len > 0 and sync_reader.matchedCount() > 0) break;
        ddsz.transport.sleepMs(1);
    }
    try std.testing.expect(sync_writer.matched.items.len > 0);
    try std.testing.expect(sync_reader.matchedCount() > 0);

    const sync_payload = try makePayload(std.testing.allocator, 0xb501);
    defer std.testing.allocator.free(sync_payload);
    try sync_writer.write(sync_payload);
    try std.testing.expectEqual(@as(u32, 0), sync_writer.pending_count.load(.acquire));
    try std.testing.expect(sync_reader.waitForData(2000));
    const sync_sample = sync_reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sync_sample.payload);
    try std.testing.expectEqualSlices(u8, sync_payload, sync_sample.payload);
}

test "super client receives discovery for unrelated topics" {
    const domain: u32 = 208;
    var server = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-super-server",
        .discovery_server_mode = true,
        .metatraffic_port = 0,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server.deinit();
    const servers = [_]ddsz.transport.Address{.{
        .ip = .{ 127, 0, 0, 1 },
        .port = server.ports.unicast_metatraffic,
    }};

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-super-publisher",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/super/published", "TestSample", .{
        .qos = .{ .history = .{ .kind = .keep_last, .depth = 8 } },
    });
    defer publisher.destroyWriter(writer);

    // A normal client with no endpoints on the published topic must not learn
    // about the writer; the super client must learn every endpoint.
    var normal = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-super-normal",
        .discovery_servers = &servers,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer normal.deinit();
    var super = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-super-client",
        .discovery_servers = &servers,
        .discovery_server_super_client = true,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer super.deinit();

    const deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try server.step(2);
        try publisher.step(2);
        try normal.step(2);
        try super.step(2);
        if (super.remoteEndpointCount() > 0) break;
    }
    try std.testing.expect(super.remoteEndpointCount() > 0);

    const endpoints = try super.snapshotEndpoints(std.testing.allocator);
    defer ddsz.Participant.freeEndpointSnapshot(std.testing.allocator, endpoints);
    var found_topic = false;
    for (endpoints) |info| {
        if (std.mem.eql(u8, info.topic_name, "ddsz/super/published")) found_topic = true;
    }
    try std.testing.expect(found_topic);

    // Give the relay more time: the normal client has no matching endpoint,
    // so the server must keep the writer hidden from it.
    const settle_deadline = types.monotonicNanos() + 300 * std.time.ns_per_ms;
    while (types.monotonicNanos() < settle_deadline) {
        try server.step(2);
        try publisher.step(2);
        try normal.step(2);
        try super.step(2);
    }
    try std.testing.expectEqual(@as(usize, 0), normal.remoteEndpointCount());
}

test "super client requires discovery servers" {
    try std.testing.expectError(error.InvalidConfig, ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 209,
        .name = "ds-super-invalid",
        .discovery_server_super_client = true,
    }));
}

test "discovery server relays over TCP" {
    const domain: u32 = 210;
    var server = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-tcp-server",
        .discovery_server_mode = true,
        .tcp_only = true,
        .tcp_port = 0,
        .tcp_dialect = .fastdds,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server.deinit();
    const server_tcp = server.tcp.?.listen_port;
    try std.testing.expect(server_tcp != 0);
    const servers = [_]ddsz.transport.Address{.{
        .kind = .tcp,
        .ip = .{ 127, 0, 0, 1 },
        .port = server_tcp,
        .logical_port = server_tcp,
    }};

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-tcp-publisher",
        .discovery_servers = &servers,
        .tcp_port = 0,
        .tcp_dialect = .fastdds,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/ds-tcp", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer publisher.destroyWriter(writer);

    var subscriber = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-tcp-subscriber",
        .discovery_servers = &servers,
        .tcp_port = 0,
        .tcp_dialect = .fastdds,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer subscriber.deinit();
    const reader = try subscriber.createReader("ddsz/ds-tcp", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer subscriber.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);
    try std.testing.expect(reader.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 0xc501);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.queuedCount() == 0 and types.monotonicNanos() < data_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
    }
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

test "discovery server relays over IPv6" {
    const domain: u32 = 211;
    const loopback6 = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    var server = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-v6-server",
        .discovery_server_mode = true,
        .metatraffic_port = 0,
        .interface_ip_v6 = loopback6,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server.deinit();
    const server_port = server.ports.unicast_metatraffic;
    try std.testing.expect(server_port != 0);
    const servers = [_]ddsz.transport.Address{.{
        .family = .v6,
        .ip6 = loopback6,
        .port = server_port,
    }};

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-v6-publisher",
        .discovery_servers = &servers,
        .interface_ip_v6 = loopback6,
        .multicast = false,
        .multicast_v6 = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/ds-v6", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer publisher.destroyWriter(writer);

    var subscriber = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-v6-subscriber",
        .discovery_servers = &servers,
        .interface_ip_v6 = loopback6,
        .multicast = false,
        .multicast_v6 = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer subscriber.deinit();
    const reader = try subscriber.createReader("ddsz/ds-v6", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer subscriber.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 8 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);
    try std.testing.expect(reader.matched.items.len > 0);

    const v6_payload = try makePayload(std.testing.allocator, 0xc601);
    defer std.testing.allocator.free(v6_payload);
    try writer.write(v6_payload);

    const v6_data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.queuedCount() == 0 and types.monotonicNanos() < v6_data_deadline) {
        try server.step(2);
        try publisher.step(2);
        try subscriber.step(2);
    }
    const v6_sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(v6_sample.payload);
    try std.testing.expectEqualSlices(u8, v6_payload, v6_sample.payload);
}

test "discovery server peering over TCP" {
    const domain: u32 = 212;
    const prefix0 = ddsz.dds.participant.discoveryServerPrefixForId(0);
    const prefix1 = ddsz.dds.participant.discoveryServerPrefixForId(1);
    const port0: u16 = 42212;
    const port1: u16 = 42213;

    const peers0 = [_]ddsz.transport.Address{.{
        .kind = .tcp,
        .ip = .{ 127, 0, 0, 1 },
        .port = port1,
        .logical_port = port1,
    }};
    const peers1 = [_]ddsz.transport.Address{.{
        .kind = .tcp,
        .ip = .{ 127, 0, 0, 1 },
        .port = port0,
        .logical_port = port0,
    }};
    const prefixes0 = [_]ddsz.rtps.types.GuidPrefix{prefix1};
    const prefixes1 = [_]ddsz.rtps.types.GuidPrefix{prefix0};

    var server0 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-tcp-peer-0",
        .discovery_server_mode = true,
        .tcp_only = true,
        .tcp_port = port0,
        .tcp_dialect = .fastdds,
        .guid_prefix = prefix0,
        .participant_id = 0,
        .discovery_server_peers = &peers0,
        .discovery_server_peer_prefixes = &prefixes0,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server0.deinit();
    var server1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-tcp-peer-1",
        .discovery_server_mode = true,
        .tcp_only = true,
        .tcp_port = port1,
        .tcp_dialect = .fastdds,
        .guid_prefix = prefix1,
        .participant_id = 1,
        .discovery_server_peers = &peers1,
        .discovery_server_peer_prefixes = &prefixes1,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer server1.deinit();

    const servers0 = [_]ddsz.transport.Address{.{
        .kind = .tcp,
        .ip = .{ 127, 0, 0, 1 },
        .port = port0,
        .logical_port = port0,
    }};
    const servers1 = [_]ddsz.transport.Address{.{
        .kind = .tcp,
        .ip = .{ 127, 0, 0, 1 },
        .port = port1,
        .logical_port = port1,
    }};

    var publisher = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-tcp-peer-publisher",
        .discovery_servers = &servers0,
        .discovery_server_guid_prefix = prefix0,
        .tcp_port = 0,
        .tcp_dialect = .fastdds,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer publisher.deinit();
    const writer = try publisher.createWriter("ddsz/ds-tcp-peer", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer publisher.destroyWriter(writer);

    var subscriber = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = domain,
        .name = "ds-tcp-peer-subscriber",
        .discovery_servers = &servers1,
        .discovery_server_guid_prefix = prefix1,
        .tcp_port = 0,
        .tcp_dialect = .fastdds,
        .multicast = false,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer subscriber.deinit();
    const reader = try subscriber.createReader("ddsz/ds-tcp-peer", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 8 },
        },
    });
    defer subscriber.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try server0.step(2);
        try server1.step(2);
        try publisher.step(2);
        try subscriber.step(2);
        if (writer.matched.items.len > 0 and reader.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);
    try std.testing.expect(reader.matched.items.len > 0);

    const payload = try makePayload(std.testing.allocator, 0xc701);
    defer std.testing.allocator.free(payload);
    try writer.write(payload);

    const data_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (reader.queuedCount() == 0 and types.monotonicNanos() < data_deadline) {
        try server0.step(2);
        try server1.step(2);
        try publisher.step(2);
        try subscriber.step(2);
    }
    const sample = reader.take(std.testing.allocator) orelse return error.Timeout;
    defer std.testing.allocator.free(sample.payload);
    try std.testing.expectEqualSlices(u8, payload, sample.payload);
}

const idl_generated = @import("testdata/idl_generated.zig");

const HandNodeInner = struct {
    value: i32,
    children: ddsz.Sequence(HandNode, 4),
};
const HandNode = ddsz.AppendableNamed(HandNodeInner, "idl_fixture::Node");

const HandMutualAInner = struct {
    value: i32,
    partners: ddsz.Sequence(HandMutualB, 2),
};
const HandMutualA = ddsz.AppendableNamed(HandMutualAInner, "idl_fixture::MutualA");
const HandMutualBInner = struct {
    value: i32,
    partners: ddsz.Sequence(HandMutualA, 2),
};
const HandMutualB = ddsz.AppendableNamed(HandMutualBInner, "idl_fixture::MutualB");

const HandIntChoicePayload = union(enum) {
    one: i32,
    many: cdr.Str,
    other: f64,
};
const HandIntChoice = struct {
    pub const xtypes_union = ddsz.UnionInfo{
        .discriminator = i32,
        .name = "idl_fixture::IntChoice",
        .cases = &.{
            .{ .field = "one", .labels = &.{1} },
            .{ .field = "many", .labels = &.{ 2, 3 } },
            .{ .field = "other", .is_default = true },
        },
    };
    discriminator: i32,
    payload: HandIntChoicePayload,
};

const HandIdSampleInner = struct {
    pub const xtypes_member_ids = [_]u32{ 5, 2 };
    first: i32,
    second: cdr.Str,
};
const HandIdSample = ddsz.MutableNamed(HandIdSampleInner, "idl_fixture::IdSample");

const HandExplicitColor = enum(u32) {
    RED = 1,
    GREEN = 5,
    BLUE = 6,
    pub const xtypes_default_literal = "BLUE";
};

const HandNonSerializedSample = struct {
    pub const xtypes_non_serialized = &[_][]const u8{"cached"};
    cached: i32,
    value: i32,
};

const HandCriticalSampleInner = struct {
    pub const xtypes_must_understand = &[_][]const u8{"critical"};
    critical: i32,
    other: i32,
};
const HandCriticalSample = ddsz.MutableNamed(HandCriticalSampleInner, "idl_fixture::CriticalSample");

const HandAppendableChoicePayload = union(enum) {
    one: i32,
    other: cdr.Str,
};
const HandAppendableChoice = struct {
    pub const xtypes_union = ddsz.UnionInfo{
        .discriminator = i32,
        .name = "idl_fixture::AppendableChoice",
        .extensibility = .appendable,
        .cases = &.{
            .{ .field = "one", .labels = &.{1} },
            .{ .field = "other", .is_default = true },
        },
    };
    discriminator: i32,
    payload: HandAppendableChoicePayload,
};

const HandMutableChoicePayload = union(enum) {
    one: i32,
    other: cdr.Str,
};
const HandMutableChoice = struct {
    pub const xtypes_union = ddsz.UnionInfo{
        .discriminator = i32,
        .name = "idl_fixture::MutableChoice",
        .extensibility = .mutable,
        .cases = &.{
            .{ .field = "one", .labels = &.{1} },
            .{ .field = "other", .is_default = true },
        },
    };
    discriminator: i32,
    payload: HandMutableChoicePayload,
};

const HandKeyPart = struct {
    pub const xtypes_key_fields = &[_][]const u8{"id"};
    id: i32,
    ignored: i32,
};
const HandNestedKeyed = struct {
    pub const xtypes_key_fields = &[_][]const u8{ "part", "tag" };
    part: HandKeyPart,
    tag: i32,
};

test "idl compiler fixture is up to date" {
    var compiler = ddsz.idl.Compiler.init(std.testing.allocator, .{
        .source_name = "tests/testdata/idl_fixture.idl",
    });
    defer compiler.deinit();
    const generated = try compiler.compileSource(@embedFile("testdata/idl_fixture.idl"));
    try std.testing.expectEqualStrings(@embedFile("testdata/idl_generated.zig"), generated);
}

test "generated IDL @default values initialize absent members" {
    const F = idl_generated.idl_fixture;
    try std.testing.expect(F.ENABLED);

    const defaults = F.DefaultsSample.xtypesDefaultValue();
    try std.testing.expect(defaults.enabled);
    try std.testing.expectEqual(@as(i32, -7), defaults.offset);
    try std.testing.expectEqual(@as(f64, 1.5), defaults.ratio);
    try std.testing.expectEqualStrings("hi", defaults.name.value);
    try std.testing.expectEqual(@as(usize, 1), defaults.wide.value.len);
    try std.testing.expectEqual(@as(u16, 'w'), defaults.wide.value[0]);
    try std.testing.expectEqualSlices(bool, &[_]bool{ false, true }, &defaults.flags);
    try std.testing.expectEqual(@as(i32, 0), defaults.sequence);

    // Zig field defaults apply when the application omits them.
    const sample = F.DefaultsSample{
        .flags = .{ false, false },
        .sequence = 1,
        .map = 2,
        .component = 3,
    };
    try std.testing.expect(sample.enabled);
    try std.testing.expectEqual(@as(i32, -7), sample.offset);
    try std.testing.expectEqualStrings("hi", sample.name.value);

    const gpa = std.testing.allocator;
    // An appendable writer that only serialized `first` leaves the reader's
    // remaining members at their declared defaults.
    const ShortInner = struct { first: i32 };
    const Short = ddsz.AppendableNamed(ShortInner, "idl_fixture::EvolvedDefaults");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var enc = cdr.Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(Short{ .value = .{ .first = 42 } });

    var dec = cdr.Decoder.initWithVersion(buf.items, .little, .v2);
    const decoded = try dec.read(F.EvolvedDefaults);
    try std.testing.expectEqual(@as(i32, 42), decoded.value.first);
    try std.testing.expectEqual(@as(i32, 9), decoded.value.second);
    try std.testing.expectEqualStrings("late", decoded.value.third.value);

    // The allocating decoder owns default strings, so freeing the result must
    // be safe even though the defaults are static data.
    var alloc_dec = cdr.Decoder.initWithVersion(buf.items, .little, .v2);
    const owned = try cdr.decodeAlloc(&alloc_dec, F.EvolvedDefaults, gpa);
    cdr.freeDecoded(F.EvolvedDefaults, &owned, gpa);

    // Mutable members absent from the payload take their defaults too.
    const MutInner = struct {
        first: i32 = 3,
        second: i32 = 9,
        third: cdr.Str = .{ .value = "late" },

        pub fn xtypesDefaultValue() @This() {
            return .{ .first = 3, .second = 9, .third = .{ .value = "late" } };
        }
        pub const xtypes_member_defaults = .{
            .first = @as(i32, 3),
            .second = @as(i32, 9),
            .third = @as(cdr.Str, .{ .value = "late" }),
        };
    };
    const Mut = ddsz.MutableNamed(MutInner, "test::MutDefaults");
    const ShortMut = ddsz.MutableNamed(struct { first: i32 }, "test::MutDefaults");
    buf.clearRetainingCapacity();
    enc = cdr.Encoder.initWithVersion(gpa, &buf, .little, .v2);
    try enc.write(ShortMut{ .value = .{ .first = 42 } });

    var mut_dec = cdr.Decoder.initWithVersion(buf.items, .little, .v2);
    const mut_value = try mut_dec.read(Mut);
    try std.testing.expectEqual(@as(i32, 42), mut_value.value.first);
    try std.testing.expectEqual(@as(i32, 9), mut_value.value.second);
    try std.testing.expectEqualStrings("late", mut_value.value.third.value);

    var mut_alloc_dec = cdr.Decoder.initWithVersion(buf.items, .little, .v2);
    const mut_owned = try cdr.decodeAlloc(&mut_alloc_dec, Mut, gpa);
    cdr.freeDecoded(Mut, &mut_owned, gpa);

    // IDL defaults are not part of XTypes type information: the generated
    // type has the same minimal TypeObjects as the equivalent hand-written
    // type without defaults.
    const HandEvolvedInner = struct { first: i32, second: i32, third: cdr.Str };
    const HandEvolved = ddsz.AppendableNamed(HandEvolvedInner, "idl_fixture::EvolvedDefaults");
    var generated_set = ddsz.dds.xtypes.buildTypeSet(F.EvolvedDefaults, &.{}, "idl_fixture::EvolvedDefaults").?;
    var hand_set = ddsz.dds.xtypes.buildTypeSet(HandEvolved, &.{}, "idl_fixture::EvolvedDefaults").?;
    try std.testing.expectEqual(hand_set.count, generated_set.count);
    for (0..hand_set.count) |index| {
        try std.testing.expectEqualSlices(u8, hand_set.minimal[index].slice(), generated_set.minimal[index].slice());
        try std.testing.expectEqualSlices(u8, &hand_set.hashes[index], &generated_set.hashes[index]);
    }
}

test "generated IDL composite defaults initialize absent members" {
    const F = idl_generated.idl_fixture;
    const defaults = F.CompositeDefaults.xtypesDefaultValue();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 1, 255 }, &defaults.bytes.value);
    try std.testing.expectEqualSlices(bool, &[_]bool{ false, true, false }, defaults.flags.value.items);
    try std.testing.expectEqualStrings("", defaults.labels[0].value);
    try std.testing.expectEqualStrings("max value", defaults.labels[1].value);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 1.125, 0.0, -1.125 }, &defaults.values);
    try std.testing.expectEqual(F.Color.RED, defaults.colors[0]);
    try std.testing.expectEqual(F.Color.BLUE, defaults.colors[1]);

    // Zig field defaults apply when the application omits them.
    const sample = F.CompositeDefaults{};
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 1, 255 }, &sample.bytes.value);
    try std.testing.expectEqualSlices(bool, &[_]bool{ false, true, false }, sample.flags.value.items);
    try std.testing.expectEqualStrings("max value", sample.labels[1].value);
    try std.testing.expectEqual(F.Color.RED, sample.colors[0]);
    try std.testing.expectEqual(F.Color.BLUE, sample.colors[1]);
}

test "idl compiler emits ROS 2 DDS type names" {
    var compiler = ddsz.idl.Compiler.init(std.testing.allocator, .{
        .source_name = "ros2.idl",
        .ros2_type_names = true,
    });
    defer compiler.deinit();
    const generated = try compiler.compileSource(
        \\module pkg {
        \\  module msg { struct Msg { long x; }; };
        \\  module srv {
        \\    struct Do_Request { long x; };
        \\    struct Do_Response { long y; };
        \\  };
        \\  module action { struct Go_Goal { long x; }; };
        \\};
    );
    try std.testing.expect(std.mem.indexOf(u8, generated, "\"pkg::msg::dds_::Msg_\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "\"pkg::srv::dds_::Do_Request_\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "\"pkg::srv::dds_::Do_Response_\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "\"pkg::action::dds_::Go_Goal_\"") != null);

    // The IDL names remain the default.
    var plain = ddsz.idl.Compiler.init(std.testing.allocator, .{ .source_name = "ros2.idl" });
    defer plain.deinit();
    const plain_generated = try plain.compileSource(
        \\module pkg { module msg { struct Msg { long x; }; }; };
    );
    try std.testing.expect(std.mem.indexOf(u8, plain_generated, "\"pkg::msg::Msg\"") != null);
}

test "generated IDL types match hand-written CDR and type information" {
    const F = idl_generated.idl_fixture;
    const HandColor = enum(u32) { RED, GREEN, BLUE };
    const HandLevelInner = enum(u32) { LOW, HIGH };
    const HandLevel = ddsz.AppendableEnum(HandLevelInner, "idl_fixture::Level");
    const HandInner = struct { value: i32 };
    const HandKeyedInner = struct {
        id: i32,
        name: cdr.BoundedStr(8),
        inner: HandInner,
        values: ddsz.Sequence(i32, 4),
        attrs: ddsz.Map(cdr.Str, i32, 2),
        note: ?cdr.Str,
        color: HandColor,
        level: HandLevel,
    };
    const HandKeyed = ddsz.AppendableNamed(HandKeyedInner, "idl_fixture::Keyed");
    const HandMutableInner = struct { id: u32, label: cdr.BoundedStr(16) };
    const HandMutable = ddsz.MutableNamed(HandMutableInner, "idl_fixture::MutableKeyed");

    var attrs_entries = [_]ddsz.Map(cdr.Str, i32, 2).Entry{
        .{ .key = .{ .value = "k" }, .value = 5 },
    };
    var values_items = [_]i32{ 1, 2, 3 };
    const generated_value = F.Keyed{ .value = .{
        .id = 7,
        .name = .{ .value = "ab" },
        .inner = .{ .value = 9 },
        .values = .{ .items = &values_items },
        .attrs = .{ .entries = &attrs_entries },
        .note = .{ .value = "hi" },
        .color = .RED,
        .level = .{ .value = .HIGH },
    } };
    const hand_value = HandKeyed{ .value = .{
        .id = 7,
        .name = .{ .value = "ab" },
        .inner = .{ .value = 9 },
        .values = .{ .items = &values_items },
        .attrs = .{ .entries = &attrs_entries },
        .note = .{ .value = "hi" },
        .color = .RED,
        .level = .{ .value = .HIGH },
    } };

    var generated_bytes: std.ArrayList(u8) = .empty;
    defer generated_bytes.deinit(std.testing.allocator);
    var generated_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &generated_bytes, .little, .v2);
    try generated_encoder.write(generated_value);

    var hand_bytes: std.ArrayList(u8) = .empty;
    defer hand_bytes.deinit(std.testing.allocator);
    var hand_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &hand_bytes, .little, .v2);
    try hand_encoder.write(hand_value);
    try std.testing.expectEqualSlices(u8, hand_bytes.items, generated_bytes.items);

    var generated_mutable_bytes: std.ArrayList(u8) = .empty;
    defer generated_mutable_bytes.deinit(std.testing.allocator);
    var generated_mutable_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &generated_mutable_bytes, .little, .v2);
    try generated_mutable_encoder.write(F.MutableKeyed{ .value = .{ .id = 3, .label = .{ .value = "x" } } });

    var hand_mutable_bytes: std.ArrayList(u8) = .empty;
    defer hand_mutable_bytes.deinit(std.testing.allocator);
    var hand_mutable_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &hand_mutable_bytes, .little, .v2);
    try hand_mutable_encoder.write(HandMutable{ .value = .{ .id = 3, .label = .{ .value = "x" } } });
    try std.testing.expectEqualSlices(u8, hand_mutable_bytes.items, generated_mutable_bytes.items);

    var decoder = cdr.Decoder.initWithVersion(generated_bytes.items, .little, .v2);
    const decoded = try cdr.decodeAlloc(&decoder, F.Keyed, std.testing.allocator);
    defer cdr.freeDecoded(F.Keyed, &decoded, std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 7), decoded.value.id);
    try std.testing.expectEqualStrings("ab", decoded.value.name.value);
    try std.testing.expectEqual(@as(i32, 9), decoded.value.inner.value);
    try std.testing.expectEqual(@as(usize, 3), decoded.value.values.items.len);
    try std.testing.expectEqual(@as(usize, 1), decoded.value.attrs.entries.len);
    try std.testing.expectEqualStrings("hi", decoded.value.note.?.value);
    try std.testing.expectEqual(F.Color.RED, decoded.value.color);
    try std.testing.expectEqual(@intFromEnum(HandLevelInner.HIGH), @intFromEnum(decoded.value.level.value));

    var generated_set = ddsz.dds.xtypes.buildTypeSet(F.Keyed, F.KeyedKeys, "idl_fixture::Keyed").?;
    var hand_set = ddsz.dds.xtypes.buildTypeSet(HandKeyed, &.{ "id", "name" }, "idl_fixture::Keyed").?;
    try std.testing.expectEqual(hand_set.count, generated_set.count);
    for (0..hand_set.count) |index| {
        try std.testing.expectEqualSlices(u8, hand_set.minimal[index].slice(), generated_set.minimal[index].slice());
        try std.testing.expectEqualSlices(u8, &hand_set.hashes[index], &generated_set.hashes[index]);
    }

    const generated_hash = try ddsz.dds.key.hash(F.Keyed, F.KeyedKeys, generated_value, std.testing.allocator);
    const hand_hash = try ddsz.dds.key.hash(HandKeyed, &.{ "id", "name" }, hand_value, std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &hand_hash, &generated_hash);

    // The generated key lists must be directly usable with the keyed API,
    // including @appendable/@mutable wrappers.
    _ = ddsz.KeyedWriter(F.Keyed, F.KeyedKeys);
    _ = ddsz.KeyedWriter(F.MutableKeyed, F.MutableKeyedKeys);

    const ColorRoot = struct { color: F.Color };
    const HandColorRoot = struct { color: HandColor };
    var color_set = ddsz.dds.xtypes.buildTypeSet(ColorRoot, &.{}, "idl_fixture::ColorRoot").?;
    var hand_color_set = ddsz.dds.xtypes.buildTypeSet(HandColorRoot, &.{}, "idl_fixture::ColorRoot").?;
    try std.testing.expectEqualSlices(u8, hand_color_set.minimal[0].slice(), color_set.minimal[0].slice());

    const HandPermissions = packed struct(u16) {
        read: bool,
        write: bool,
        exec: bool,
        _reserved: u13,
    };
    const PermissionsRoot = struct { flags: F.Permissions };
    const HandPermissionsRoot = struct { flags: HandPermissions };
    var permissions_set = ddsz.dds.xtypes.buildTypeSet(PermissionsRoot, &.{}, "idl_fixture::PermissionsRoot").?;
    var hand_permissions_set = ddsz.dds.xtypes.buildTypeSet(HandPermissionsRoot, &.{}, "idl_fixture::PermissionsRoot").?;
    try std.testing.expectEqualSlices(u8, hand_permissions_set.minimal[0].slice(), permissions_set.minimal[0].slice());

    const HandBits = struct {
        a: i8,
        b: bool,
        c: u16,
        d: i16,
        pub const xtypes_bitset_fields = .{
            .{ .name = "a", .bits = 3 },
            .{ .name = "b", .bits = 1 },
            .{ .name = "", .bits = 4 },
            .{ .name = "c", .bits = 10 },
            .{ .name = "d", .bits = 12 },
        };
    };
    const BitsRoot = struct { bits: F.Bits };
    const HandBitsRoot = struct { bits: HandBits };
    var bits_set = ddsz.dds.xtypes.buildTypeSet(BitsRoot, &.{}, "idl_fixture::BitsRoot").?;
    var hand_bits_set = ddsz.dds.xtypes.buildTypeSet(HandBitsRoot, &.{}, "idl_fixture::BitsRoot").?;
    try std.testing.expectEqualSlices(u8, hand_bits_set.minimal[0].slice(), bits_set.minimal[0].slice());

    const HandChoice = union(HandColor) { RED: i32, GREEN: cdr.Str, BLUE: i32 };
    var choice_set = ddsz.dds.xtypes.buildTypeSet(F.Choice, &.{}, "idl_fixture::Choice").?;
    var hand_choice_set = ddsz.dds.xtypes.buildTypeSet(HandChoice, &.{}, "idl_fixture::Choice").?;
    try std.testing.expectEqual(hand_choice_set.count, choice_set.count);
    for (0..hand_choice_set.count) |index| {
        try std.testing.expectEqualSlices(u8, hand_choice_set.minimal[index].slice(), choice_set.minimal[index].slice());
    }

    // Recursive IDL types use length-one SCC identifiers; the generated and
    // hand-written forms must produce the same CDR and component hash.
    var generated_grandchildren = [_]F.Node{};
    var generated_children = [_]F.Node{.{
        .value = .{ .value = 2, .children = .{ .items = &generated_grandchildren } },
    }};
    const generated_node = F.Node{ .value = .{
        .value = 1,
        .children = .{ .items = &generated_children },
    } };
    var hand_grandchildren = [_]HandNode{};
    var hand_children = [_]HandNode{.{
        .value = .{ .value = 2, .children = .{ .items = &hand_grandchildren } },
    }};
    const hand_node = HandNode{ .value = .{
        .value = 1,
        .children = .{ .items = &hand_children },
    } };

    var generated_node_bytes: std.ArrayList(u8) = .empty;
    defer generated_node_bytes.deinit(std.testing.allocator);
    var generated_node_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &generated_node_bytes, .little, .v2);
    try generated_node_encoder.write(generated_node);

    var hand_node_bytes: std.ArrayList(u8) = .empty;
    defer hand_node_bytes.deinit(std.testing.allocator);
    var hand_node_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &hand_node_bytes, .little, .v2);
    try hand_node_encoder.write(hand_node);
    try std.testing.expectEqualSlices(u8, hand_node_bytes.items, generated_node_bytes.items);

    var generated_node_set = ddsz.dds.xtypes.buildTypeSet(F.Node, &.{}, "idl_fixture::Node").?;
    var hand_node_set = ddsz.dds.xtypes.buildTypeSet(HandNode, &.{}, "idl_fixture::Node").?;
    try std.testing.expect(generated_node_set.scc_recursive[0]);
    try std.testing.expect(hand_node_set.scc_recursive[0]);
    try std.testing.expectEqualSlices(u8, hand_node_set.minimal[0].slice(), generated_node_set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &hand_node_set.hashes[0], &generated_node_set.hashes[0]);

    // Mutually recursive IDL types form a length-two SCC; the generated and
    // hand-written forms produce the same minimal objects and component hash.
    var generated_mutual = ddsz.dds.xtypes.buildTypeSet(F.MutualA, &.{}, "idl_fixture::MutualA").?;
    var hand_mutual = ddsz.dds.xtypes.buildTypeSet(HandMutualA, &.{}, "idl_fixture::MutualA").?;
    try std.testing.expectEqual(@as(usize, 2), generated_mutual.count);
    try std.testing.expectEqual(@as(usize, 2), hand_mutual.count);
    try std.testing.expect(generated_mutual.scc_recursive[1]);
    try std.testing.expectEqual(@as(i32, 2), generated_mutual.scc_length[1]);
    try std.testing.expectEqual(@as(i32, 1), generated_mutual.scc_index[1]);
    for (0..2) |index| {
        try std.testing.expectEqualSlices(u8, hand_mutual.minimal[index].slice(), generated_mutual.minimal[index].slice());
        try std.testing.expectEqualSlices(u8, &hand_mutual.hashes[index], &generated_mutual.hashes[index]);
    }

    // Custom unions (integer discriminator, multiple labels, default) match
    // the hand-written descriptor byte for byte.
    const generated_choice_value = F.IntChoice{
        .discriminator = 2,
        .payload = .{ .many = .{ .value = "x" } },
    };
    const hand_choice_value = HandIntChoice{
        .discriminator = 2,
        .payload = .{ .many = .{ .value = "x" } },
    };
    var generated_choice_bytes: std.ArrayList(u8) = .empty;
    defer generated_choice_bytes.deinit(std.testing.allocator);
    var generated_choice_encoder = cdr.Encoder.init(std.testing.allocator, &generated_choice_bytes, .little);
    try generated_choice_encoder.write(generated_choice_value);

    var hand_choice_bytes: std.ArrayList(u8) = .empty;
    defer hand_choice_bytes.deinit(std.testing.allocator);
    var hand_choice_encoder = cdr.Encoder.init(std.testing.allocator, &hand_choice_bytes, .little);
    try hand_choice_encoder.write(hand_choice_value);
    try std.testing.expectEqualSlices(u8, hand_choice_bytes.items, generated_choice_bytes.items);

    var choice_decoder = cdr.Decoder.init(generated_choice_bytes.items, .little);
    const decoded_choice = try cdr.decodeAlloc(&choice_decoder, F.IntChoice, std.testing.allocator);
    defer cdr.freeDecoded(F.IntChoice, &decoded_choice, std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 2), decoded_choice.discriminator);
    try std.testing.expectEqualStrings("x", decoded_choice.payload.many.value);

    // A discriminator outside the explicit labels selects the default member.
    var default_choice_bytes: std.ArrayList(u8) = .empty;
    defer default_choice_bytes.deinit(std.testing.allocator);
    var default_choice_encoder = cdr.Encoder.init(std.testing.allocator, &default_choice_bytes, .little);
    try default_choice_encoder.write(F.IntChoice{ .discriminator = 99, .payload = .{ .other = 2.5 } });
    var default_choice_decoder = cdr.Decoder.init(default_choice_bytes.items, .little);
    const default_choice = try default_choice_decoder.read(F.IntChoice);
    try std.testing.expectEqual(@as(i32, 99), default_choice.discriminator);
    try std.testing.expectEqual(@as(f64, 2.5), default_choice.payload.other);

    var generated_int_choice_set = ddsz.dds.xtypes.buildTypeSet(F.IntChoice, &.{}, "idl_fixture::IntChoice").?;
    var hand_int_choice_set = ddsz.dds.xtypes.buildTypeSet(HandIntChoice, &.{}, "idl_fixture::IntChoice").?;
    try std.testing.expectEqualSlices(u8, hand_int_choice_set.minimal[0].slice(), generated_int_choice_set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &hand_int_choice_set.hashes[0], &generated_int_choice_set.hashes[0]);
    const parsed_choice = ddsz.dds.xtypes.parseMinimalUnion(generated_int_choice_set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 3), parsed_choice.count);
    try std.testing.expectEqual(@as(usize, 2), parsed_choice.members[1].label_count);
    try std.testing.expectEqual(@as(i32, 3), parsed_choice.members[1].labels[1]);
    try std.testing.expect((parsed_choice.members[2].flags & ddsz.dds.xtypes.IS_DEFAULT) != 0);

    // Explicit @id values drive the mutable CDR member ids and TypeObjects.
    const generated_id_value = F.IdSample{ .value = .{
        .first = 7,
        .second = .{ .value = "x" },
    } };
    const hand_id_value = HandIdSample{ .value = .{
        .first = 7,
        .second = .{ .value = "x" },
    } };
    var generated_id_bytes: std.ArrayList(u8) = .empty;
    defer generated_id_bytes.deinit(std.testing.allocator);
    var generated_id_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &generated_id_bytes, .little, .v2);
    try generated_id_encoder.write(generated_id_value);

    var hand_id_bytes: std.ArrayList(u8) = .empty;
    defer hand_id_bytes.deinit(std.testing.allocator);
    var hand_id_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &hand_id_bytes, .little, .v2);
    try hand_id_encoder.write(hand_id_value);
    try std.testing.expectEqualSlices(u8, hand_id_bytes.items, generated_id_bytes.items);

    var id_decoder = cdr.Decoder.initWithVersion(generated_id_bytes.items, .little, .v2);
    const decoded_id = try cdr.decodeAlloc(&id_decoder, F.IdSample, std.testing.allocator);
    defer cdr.freeDecoded(F.IdSample, &decoded_id, std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 7), decoded_id.value.first);
    try std.testing.expectEqualStrings("x", decoded_id.value.second.value);

    var generated_id_set = ddsz.dds.xtypes.buildTypeSet(F.IdSample, &.{}, "idl_fixture::IdSample").?;
    var hand_id_set = ddsz.dds.xtypes.buildTypeSet(HandIdSample, &.{}, "idl_fixture::IdSample").?;
    try std.testing.expectEqualSlices(u8, hand_id_set.minimal[0].slice(), generated_id_set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &hand_id_set.hashes[0], &generated_id_set.hashes[0]);
    const parsed_id = ddsz.dds.xtypes.parseMinimalStruct(generated_id_set.rootMinimal()).?;
    try std.testing.expectEqual(@as(u32, 5), parsed_id.members[0].id);
    try std.testing.expectEqual(@as(u32, 2), parsed_id.members[1].id);

    // Nested keyed structs contribute only their key fields to the KeyHash
    // and mark those fields in their TypeObjects.
    const generated_nested = F.NestedKeyed{ .part = .{ .id = 7, .ignored = 9 }, .tag = 5 };
    const hand_nested = HandNestedKeyed{ .part = .{ .id = 7, .ignored = 9 }, .tag = 5 };
    var generated_nested_bytes: std.ArrayList(u8) = .empty;
    defer generated_nested_bytes.deinit(std.testing.allocator);
    var generated_nested_encoder = cdr.Encoder.init(std.testing.allocator, &generated_nested_bytes, .little);
    try generated_nested_encoder.write(generated_nested);

    var hand_nested_bytes: std.ArrayList(u8) = .empty;
    defer hand_nested_bytes.deinit(std.testing.allocator);
    var hand_nested_encoder = cdr.Encoder.init(std.testing.allocator, &hand_nested_bytes, .little);
    try hand_nested_encoder.write(hand_nested);
    try std.testing.expectEqualSlices(u8, hand_nested_bytes.items, generated_nested_bytes.items);

    const generated_key_hash = try ddsz.dds.key.hash(F.NestedKeyed, F.NestedKeyedKeys, generated_nested, std.testing.allocator);
    const hand_key_hash = try ddsz.dds.key.hash(HandNestedKeyed, HandNestedKeyed.xtypes_key_fields, hand_nested, std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &hand_key_hash, &generated_key_hash);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 7, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0 }, &generated_key_hash);

    var generated_nested_set = ddsz.dds.xtypes.buildTypeSet(F.NestedKeyed, F.NestedKeyedKeys, "idl_fixture::NestedKeyed").?;
    var hand_nested_set = ddsz.dds.xtypes.buildTypeSet(HandNestedKeyed, HandNestedKeyed.xtypes_key_fields, "idl_fixture::NestedKeyed").?;
    try std.testing.expectEqual(@as(usize, 2), generated_nested_set.count);
    try std.testing.expectEqualSlices(u8, hand_nested_set.minimal[0].slice(), generated_nested_set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &hand_nested_set.hashes[0], &generated_nested_set.hashes[0]);
    const nested_inner = ddsz.dds.xtypes.parseMinimalStruct(generated_nested_set.minimal[0].slice()).?;
    try std.testing.expect((nested_inner.members[0].flags & ddsz.dds.xtypes.IS_KEY) != 0);
    try std.testing.expect((nested_inner.members[1].flags & ddsz.dds.xtypes.IS_KEY) == 0);

    _ = ddsz.KeyedWriter(F.NestedKeyed, F.NestedKeyedKeys);

    // Explicit enum values and the default literal are carried into the
    // TypeObject and match a hand-written enum.
    const GeneratedExplicitColorRoot = struct { color: F.ExplicitColor };
    const HandExplicitColorRoot = struct { color: HandExplicitColor };
    var generated_enum_set = ddsz.dds.xtypes.buildTypeSet(GeneratedExplicitColorRoot, &.{}, "idl_fixture::ExplicitColorRoot").?;
    var hand_enum_set = ddsz.dds.xtypes.buildTypeSet(HandExplicitColorRoot, &.{}, "idl_fixture::ExplicitColorRoot").?;
    try std.testing.expectEqualSlices(u8, hand_enum_set.minimal[0].slice(), generated_enum_set.minimal[0].slice());
    try std.testing.expectEqualSlices(u8, &hand_enum_set.hashes[0], &generated_enum_set.hashes[0]);
    const parsed_enum = ddsz.dds.xtypes.parseMinimalEnum(generated_enum_set.minimal[0].slice()).?;
    try std.testing.expectEqual(@as(usize, 3), parsed_enum.count);
    try std.testing.expectEqual(@as(i32, 1), parsed_enum.literals[0].value);
    try std.testing.expectEqual(@as(i32, 5), parsed_enum.literals[1].value);
    try std.testing.expectEqual(@as(i32, 6), parsed_enum.literals[2].value);
    try std.testing.expect((parsed_enum.literals[2].flags & ddsz.dds.xtypes.IS_DEFAULT) != 0);

    // Appendable and mutable unions carry a DHEADER (and EMHEADERs for
    // mutable) and advertise the matching TypeObject flag.
    const generated_appendable = F.AppendableChoice{ .discriminator = 1, .payload = .{ .one = 7 } };
    const hand_appendable = HandAppendableChoice{ .discriminator = 1, .payload = .{ .one = 7 } };
    var generated_appendable_bytes: std.ArrayList(u8) = .empty;
    defer generated_appendable_bytes.deinit(std.testing.allocator);
    var generated_appendable_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &generated_appendable_bytes, .little, .v2);
    try generated_appendable_encoder.write(generated_appendable);
    var hand_appendable_bytes: std.ArrayList(u8) = .empty;
    defer hand_appendable_bytes.deinit(std.testing.allocator);
    var hand_appendable_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &hand_appendable_bytes, .little, .v2);
    try hand_appendable_encoder.write(hand_appendable);
    try std.testing.expectEqualSlices(u8, hand_appendable_bytes.items, generated_appendable_bytes.items);
    var appendable_decoder = cdr.Decoder.initWithVersion(generated_appendable_bytes.items, .little, .v2);
    const decoded_appendable = try appendable_decoder.read(F.AppendableChoice);
    try std.testing.expectEqual(@as(i32, 7), decoded_appendable.payload.one);

    const generated_mutable = F.MutableChoice{ .discriminator = 1, .payload = .{ .one = 7 } };
    const hand_mutable = HandMutableChoice{ .discriminator = 1, .payload = .{ .one = 7 } };
    var generated_mut_choice_bytes: std.ArrayList(u8) = .empty;
    defer generated_mut_choice_bytes.deinit(std.testing.allocator);
    var generated_mut_choice_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &generated_mut_choice_bytes, .little, .v2);
    try generated_mut_choice_encoder.write(generated_mutable);
    var hand_mut_choice_bytes: std.ArrayList(u8) = .empty;
    defer hand_mut_choice_bytes.deinit(std.testing.allocator);
    var hand_mut_choice_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &hand_mut_choice_bytes, .little, .v2);
    try hand_mut_choice_encoder.write(hand_mutable);
    try std.testing.expectEqualSlices(u8, hand_mut_choice_bytes.items, generated_mut_choice_bytes.items);
    var mut_choice_decoder = cdr.Decoder.initWithVersion(generated_mut_choice_bytes.items, .little, .v2);
    const decoded_mutable = try mut_choice_decoder.read(F.MutableChoice);
    try std.testing.expectEqual(@as(i32, 7), decoded_mutable.payload.one);

    var generated_appendable_set = ddsz.dds.xtypes.buildTypeSet(F.AppendableChoice, &.{}, "idl_fixture::AppendableChoice").?;
    var hand_appendable_set = ddsz.dds.xtypes.buildTypeSet(HandAppendableChoice, &.{}, "idl_fixture::AppendableChoice").?;
    try std.testing.expectEqualSlices(u8, hand_appendable_set.minimal[0].slice(), generated_appendable_set.minimal[0].slice());
    const appendable_info = ddsz.dds.xtypes.parseMinimalUnion(generated_appendable_set.rootMinimal()).?;
    try std.testing.expectEqual(ddsz.dds.xtypes.IS_APPENDABLE, appendable_info.flags & (ddsz.dds.xtypes.IS_FINAL | ddsz.dds.xtypes.IS_APPENDABLE | ddsz.dds.xtypes.IS_MUTABLE));

    var generated_mut_choice_set = ddsz.dds.xtypes.buildTypeSet(F.MutableChoice, &.{}, "idl_fixture::MutableChoice").?;
    var hand_mut_choice_set = ddsz.dds.xtypes.buildTypeSet(HandMutableChoice, &.{}, "idl_fixture::MutableChoice").?;
    try std.testing.expectEqualSlices(u8, hand_mut_choice_set.minimal[0].slice(), generated_mut_choice_set.minimal[0].slice());
    const mut_choice_info = ddsz.dds.xtypes.parseMinimalUnion(generated_mut_choice_set.rootMinimal()).?;
    try std.testing.expectEqual(ddsz.dds.xtypes.IS_MUTABLE, mut_choice_info.flags & (ddsz.dds.xtypes.IS_FINAL | ddsz.dds.xtypes.IS_APPENDABLE | ddsz.dds.xtypes.IS_MUTABLE));

    // Must-understand members set the EMHEADER flag and the TypeObject flag;
    // an unknown must-understand member makes the sample undecodable.
    const generated_critical = F.CriticalSample{ .value = .{ .critical = 1, .other = 2 } };
    const hand_critical = HandCriticalSample{ .value = .{ .critical = 1, .other = 2 } };
    var generated_critical_bytes: std.ArrayList(u8) = .empty;
    defer generated_critical_bytes.deinit(std.testing.allocator);
    var generated_critical_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &generated_critical_bytes, .little, .v2);
    try generated_critical_encoder.write(generated_critical);
    var hand_critical_bytes: std.ArrayList(u8) = .empty;
    defer hand_critical_bytes.deinit(std.testing.allocator);
    var hand_critical_encoder = cdr.Encoder.initWithVersion(std.testing.allocator, &hand_critical_bytes, .little, .v2);
    try hand_critical_encoder.write(hand_critical);
    try std.testing.expectEqualSlices(u8, hand_critical_bytes.items, generated_critical_bytes.items);

    var critical_decoder = cdr.Decoder.initWithVersion(generated_critical_bytes.items, .little, .v2);
    const decoded_critical = try critical_decoder.read(F.CriticalSample);
    try std.testing.expectEqual(@as(i32, 1), decoded_critical.value.critical);
    try std.testing.expectEqual(@as(i32, 2), decoded_critical.value.other);

    var generated_critical_set = ddsz.dds.xtypes.buildTypeSet(F.CriticalSample, &.{}, "idl_fixture::CriticalSample").?;
    var hand_critical_set = ddsz.dds.xtypes.buildTypeSet(HandCriticalSample, &.{}, "idl_fixture::CriticalSample").?;
    try std.testing.expectEqualSlices(u8, hand_critical_set.minimal[0].slice(), generated_critical_set.minimal[0].slice());
    const critical_info = ddsz.dds.xtypes.parseMinimalStruct(generated_critical_set.rootMinimal()).?;
    try std.testing.expect((critical_info.members[0].flags & ddsz.dds.xtypes.IS_MUST_UNDERSTAND) != 0);

    var unknown_mu: std.ArrayList(u8) = .empty;
    defer unknown_mu.deinit(std.testing.allocator);
    try unknown_mu.appendSlice(std.testing.allocator, &.{ 8, 0, 0, 0 }); // DHEADER
    try unknown_mu.appendSlice(std.testing.allocator, &.{ 9, 0, 0, 160 }); // member 9, MU, LC 2
    try unknown_mu.appendSlice(std.testing.allocator, &.{ 0, 0, 0, 0 });
    var unknown_mu_decoder = cdr.Decoder.initWithVersion(unknown_mu.items, .little, .v2);
    try std.testing.expectError(error.UnknownMustUnderstandMember, unknown_mu_decoder.read(F.CriticalSample));

    // Non-serialized members stay in the Zig type but are absent from the
    // wire format and the TypeObject.
    const generated_non_serialized = F.NonSerializedSample{ .cached = 9, .value = 7 };
    const hand_non_serialized = HandNonSerializedSample{ .cached = 9, .value = 7 };
    var generated_non_serialized_bytes: std.ArrayList(u8) = .empty;
    defer generated_non_serialized_bytes.deinit(std.testing.allocator);
    var generated_non_serialized_encoder = cdr.Encoder.init(std.testing.allocator, &generated_non_serialized_bytes, .little);
    try generated_non_serialized_encoder.write(generated_non_serialized);
    var hand_non_serialized_bytes: std.ArrayList(u8) = .empty;
    defer hand_non_serialized_bytes.deinit(std.testing.allocator);
    var hand_non_serialized_encoder = cdr.Encoder.init(std.testing.allocator, &hand_non_serialized_bytes, .little);
    try hand_non_serialized_encoder.write(hand_non_serialized);
    try std.testing.expectEqualSlices(u8, hand_non_serialized_bytes.items, generated_non_serialized_bytes.items);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0 }, generated_non_serialized_bytes.items);

    var non_serialized_decoder = cdr.Decoder.init(generated_non_serialized_bytes.items, .little);
    const decoded_non_serialized = try non_serialized_decoder.read(F.NonSerializedSample);
    try std.testing.expectEqual(@as(i32, 0), decoded_non_serialized.cached);
    try std.testing.expectEqual(@as(i32, 7), decoded_non_serialized.value);

    var generated_non_serialized_set = ddsz.dds.xtypes.buildTypeSet(F.NonSerializedSample, &.{}, "idl_fixture::NonSerializedSample").?;
    var hand_non_serialized_set = ddsz.dds.xtypes.buildTypeSet(HandNonSerializedSample, &.{}, "idl_fixture::NonSerializedSample").?;
    try std.testing.expectEqualSlices(u8, hand_non_serialized_set.minimal[0].slice(), generated_non_serialized_set.minimal[0].slice());
    const non_serialized_info = ddsz.dds.xtypes.parseMinimalStruct(generated_non_serialized_set.rootMinimal()).?;
    try std.testing.expectEqual(@as(usize, 1), non_serialized_info.count);
}

test "self-recursive typed endpoints exchange data with SCC type information" {
    const Node = struct { id: u32, children: []const @This() };
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 137,
        .name = "scc-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 137,
        .name = "scc-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(Node).init(&p1, "ddsz/scc", "ddsz::Node", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(Node).init(&p2, "ddsz/scc", "ddsz::Node", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    const child = Node{ .id = 2, .children = &.{} };
    const children = [_]Node{child};
    const root = Node{ .id = 1, .children = &children };
    try writer.write(root);

    var received: ?Node = null;
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (try reader.takeAlloc(std.testing.allocator)) |value| {
            received = value;
            break;
        }
    }
    try std.testing.expect(received != null);
    var value = received.?;
    defer cdr.freeDecoded(Node, &value, std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), value.id);
    try std.testing.expectEqual(@as(usize, 1), value.children.len);
    try std.testing.expectEqual(@as(u32, 2), value.children[0].id);
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
}

const MutualSampleA = struct { id: u32, b: []const MutualSampleB };
const MutualSampleB = struct { id: u32, a: []const MutualSampleA };

test "mutually recursive typed endpoints match through SCC identifiers" {
    var p1 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 138,
        .name = "mutual-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(std.testing.allocator, .{
        .domain_id = 138,
        .name = "mutual-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    var writer = try ddsz.TypedWriter(MutualSampleA).init(&p1, "ddsz/mutual", "ddsz::MutualSampleA", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(MutualSampleA).init(&p2, "ddsz/mutual", "ddsz::MutualSampleA", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();
    try pumpUntilMatched(writer.local, reader.local, &p1, &p2, 3000);

    try std.testing.expectEqual(@as(i32, 2), writer.local.type_scc_length);
    try std.testing.expectEqual(@as(i32, 1), writer.local.type_scc_index);
    try std.testing.expectEqual(@as(i32, 2), reader.local.type_scc_length);
    try std.testing.expectEqual(@as(i32, 1), reader.local.type_scc_index);

    const leaf_a = [_]MutualSampleA{};
    const inner_b = [_]MutualSampleB{.{
        .id = 2,
        .a = &leaf_a,
    }};
    try writer.write(.{ .id = 1, .b = &inner_b });

    var received: ?MutualSampleA = null;
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        if (try reader.takeAlloc(std.testing.allocator)) |value| {
            received = value;
            break;
        }
    }
    try std.testing.expect(received != null);
    var value = received.?;
    defer cdr.freeDecoded(MutualSampleA, &value, std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), value.id);
    try std.testing.expectEqual(@as(usize, 1), value.b.len);
    try std.testing.expectEqual(@as(u32, 2), value.b[0].id);
    try std.testing.expectEqual(@as(usize, 0), value.b[0].a.len);
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());

    // The registry keys each SCC member separately instead of collapsing
    // both members onto the shared component hash.
    const snapshot = try p1.snapshotTypeObjects(std.testing.allocator);
    defer ddsz.Participant.freeTypeObjectSnapshot(std.testing.allocator, snapshot);
    var found_root = false;
    var found_dependency = false;
    for (snapshot) |info| {
        if (info.scc_length == 2 and info.scc_index == 1) found_root = true;
        if (info.scc_length == 2 and info.scc_index == 2) found_dependency = true;
    }
    try std.testing.expect(found_root);
    try std.testing.expect(found_dependency);
}

test "FastDDS participant profiles configure discovery and data exchange" {
    const allocator = std.testing.allocator;
    const domain: u32 = 133;
    const p1_meta = try ddsz.transport.Ports.unicastMetatraffic(domain, 50);
    const p2_meta = try ddsz.transport.Ports.unicastMetatraffic(domain, 51);
    const xml = try std.fmt.allocPrint(allocator,
        \\<dds>
        \\  <transport_descriptors>
        \\    <transport_descriptor>
        \\      <transport_id>loopback</transport_id>
        \\      <type>UDPv4</type>
        \\      <interfaceWhiteList><address>127.0.0.1</address></interfaceWhiteList>
        \\    </transport_descriptor>
        \\  </transport_descriptors>
        \\  <profiles>
        \\    <participant profile_name="writer">
        \\      <domainId>{d}</domainId>
        \\      <rtps>
        \\        <name>profile-writer</name>
        \\        <participantID>50</participantID>
        \\        <userTransports><id>loopback</id></userTransports>
        \\        <builtin>
        \\          <avoid_builtin_multicast>true</avoid_builtin_multicast>
        \\          <initialPeersList>
        \\            <locator><udpv4><address>127.0.0.1</address><port>{d}</port></udpv4></locator>
        \\          </initialPeersList>
        \\        </builtin>
        \\      </rtps>
        \\    </participant>
        \\    <participant profile_name="reader">
        \\      <domainId>{d}</domainId>
        \\      <rtps>
        \\        <name>profile-reader</name>
        \\        <participantID>51</participantID>
        \\        <userTransports><id>loopback</id></userTransports>
        \\        <builtin>
        \\          <avoid_builtin_multicast>true</avoid_builtin_multicast>
        \\          <initialPeersList>
        \\            <locator><udpv4><address>127.0.0.1</address><port>{d}</port></udpv4></locator>
        \\          </initialPeersList>
        \\        </builtin>
        \\      </rtps>
        \\    </participant>
        \\  </profiles>
        \\</dds>
    , .{ domain, p2_meta, domain, p1_meta });
    defer allocator.free(xml);

    var profiles = try ddsz.dds.qos_profiles.Profiles.init(allocator, xml);
    defer profiles.deinit();

    var writer_config = ddsz.ParticipantConfig{};
    _ = try ddsz.dds.participant.applyParticipantProfile(&writer_config, &profiles, "writer");
    try std.testing.expectEqual(domain, writer_config.domain_id);
    try std.testing.expectEqualStrings("profile-writer", writer_config.name);
    try std.testing.expectEqual(@as(?u16, 50), writer_config.participant_id);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &writer_config.interface_ip);
    try std.testing.expect(!writer_config.multicast);
    try std.testing.expectEqual(@as(usize, 1), writer_config.initial_peers.len);
    try std.testing.expectEqual(p2_meta, writer_config.initial_peers[0].port);

    var reader_config = ddsz.ParticipantConfig{};
    _ = try ddsz.dds.participant.applyParticipantProfile(&reader_config, &profiles, "reader");
    try std.testing.expectEqualStrings("profile-reader", reader_config.name);
    try std.testing.expectEqual(@as(?u16, 51), reader_config.participant_id);
    try std.testing.expectEqual(p1_meta, reader_config.initial_peers[0].port);

    var p1 = try ddsz.Participant.init(allocator, writer_config);
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, reader_config);
    defer p2.deinit();
    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/profile", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/profile", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer p2.destroyReader(reader);
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    try writer.write("profile!");
    const deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    var sample: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline) {
        try p1.step(5);
        try p2.step(5);
        sample = reader.take(allocator);
        if (sample != null) break;
    }
    const got = sample orelse return error.MissingSample;
    defer allocator.free(got.payload);
    // RTPS pads a submessage to a 4-byte boundary, so keep the raw test
    // payload aligned; a 7-byte payload would arrive with its padding byte.
    try std.testing.expectEqualStrings("profile!", got.payload);
}

test "local IPC accelerates same-host user data" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-local-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 148,
        .name = "local-ipc-writer",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 148,
        .name = "local-ipc-reader",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/local-ipc", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    const reader = try p2.createReader("ddsz/local-ipc", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(allocator, 0x5A5A1234);
    defer allocator.free(payload);
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(5);
        try p2.step(5);
        received = reader.take(allocator);
    }
    try std.testing.expect(received != null);
    defer allocator.free(received.?.payload);
    try std.testing.expectEqual(@as(u32, 0x5A5A1234), try decodePayload(allocator, received.?.payload));

    try std.testing.expect(p1.local_bus != null);
    try std.testing.expect(p2.local_bus != null);
    try std.testing.expect(p1.local_bus.?.published > 0);
    try std.testing.expect(p2.local_bus.?.received > 0);
}

test "local IPC reliable history is released by ACKs" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-local-ack-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 149,
        .name = "local-ipc-ack-writer",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 149,
        .name = "local-ipc-ack-reader",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/local-ipc-ack", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 64 },
        },
    });
    const reader = try p2.createReader("ddsz/local-ipc-ack", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 64 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(allocator, 0x600DF00D);
    defer allocator.free(payload);

    // More samples than the writer history depth: the writes only continue
    // when the reader's local ACKs release acknowledged history.
    const total: usize = 256;
    const chunk: usize = 32;
    var sent: usize = 0;
    var received_count: usize = 0;
    const deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
    while (received_count < total and types.monotonicNanos() < deadline) {
        var i: usize = 0;
        while (i < chunk and sent < total) : (i += 1) {
            try writer.write(payload);
            sent += 1;
        }
        try p2.step(1);
        try p1.step(1);
        while (reader.take(allocator)) |sample| {
            allocator.free(sample.payload);
            received_count += 1;
        }
    }
    try std.testing.expectEqual(total, received_count);
    try std.testing.expect(p1.local_bus.?.published >= total);
    try std.testing.expect(p2.local_bus.?.received >= total);
}

test "local IPC batch writes stay on shared memory" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-local-batch-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 150,
        .name = "local-ipc-batch-writer",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 150,
        .name = "local-ipc-batch-reader",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);

    const writer = try p1.createWriter("ddsz/local-ipc-batch", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .history = .{ .kind = .keep_last, .depth = 128 },
        },
    });
    const reader = try p2.createReader("ddsz/local-ipc-batch", "TestSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .history = .{ .kind = .keep_last, .depth = 128 },
        },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const payload = try makePayload(allocator, 0x0BADF00D);
    defer allocator.free(payload);
    var batch: [64][]const u8 = undefined;
    for (&batch) |*entry| entry.* = payload;
    try writer.writeBatch(&batch);

    // A second batch larger than one IPC block exercises the chunk loop: 32
    // 4 KiB payloads need multiple batch envelopes.
    const big_payload = try allocator.alloc(u8, 4096);
    defer allocator.free(big_payload);
    @memset(big_payload, 0xCD);
    big_payload[0] = 0;
    big_payload[1] = 1;
    big_payload[2] = 0;
    big_payload[3] = 0;
    var big_batch: [32][]const u8 = undefined;
    for (&big_batch) |*entry| entry.* = big_payload;
    try writer.writeBatch(&big_batch);

    const total = batch.len + big_batch.len;
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    var received_count: usize = 0;
    while (received_count < total and types.monotonicNanos() < deadline) {
        try p1.step(1);
        try p2.step(1);
        while (reader.take(allocator)) |sample| {
            allocator.free(sample.payload);
            received_count += 1;
        }
    }
    try std.testing.expectEqual(total, received_count);
    try std.testing.expect(p1.local_bus.?.published >= total);
}

test "local IPC zero-copy receive keeps the reader arena empty" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-local-zc-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 152,
        .name = "local-ipc-zc-writer",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 152,
        .name = "local-ipc-zc-reader",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    const writer = try p1.createWriter("ddsz/local-ipc-zc", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/local-ipc-zc", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    // Above the default zero-copy threshold (4096 bytes).
    const payload = try allocator.alloc(u8, 8192);
    defer allocator.free(payload);
    @memset(payload, 0xAB);
    payload[0] = 0;
    payload[1] = 1;
    payload[2] = 0;
    payload[3] = 0;
    try writer.write(payload);

    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    var loan: ?ddsz.dds.reader.Loan = null;
    while (types.monotonicNanos() < deadline and loan == null) {
        try p1.step(1);
        try p2.step(1);
        if (reader.queue.items.len != reader.queue_head) {
            loan = try reader.takeLoan(allocator, 1);
        }
    }
    try std.testing.expect(loan != null);
    defer loan.?.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), loan.?.samples.len);
    try std.testing.expectEqual(payload.len, loan.?.samples[0].payload.len);
    try std.testing.expectEqualSlices(u8, payload, loan.?.samples[0].payload);
    // The shared block was handed to the queue, not copied into the arena.
    try std.testing.expectEqual(@as(usize, 0), reader.arena.items.len);
    try std.testing.expect(p1.local_bus.?.published > 0);
}

test "local IPC zero-copy send and receive" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-local-zcsend-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 153,
        .name = "local-ipc-zcsend-writer",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 153,
        .name = "local-ipc-zcsend-reader",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    const writer = try p1.createWriter("ddsz/local-ipc-zcsend", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/local-ipc-zcsend", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    const size: usize = 8192;
    var loan = try writer.loan(&.{}, size);
    // The local bus is active, so the loan must be backed by shared memory.
    try std.testing.expect(loan.bus != null);
    @memset(loan.payload, 0xCD);
    loan.payload[0] = 0;
    loan.payload[1] = 1;
    loan.payload[2] = 0;
    loan.payload[3] = 0;
    try loan.publish(size);

    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    var received: ?ddsz.dds.participant.ReceivedSample = null;
    while (types.monotonicNanos() < deadline and received == null) {
        try p1.step(1);
        try p2.step(1);
        received = reader.take(allocator);
    }
    try std.testing.expect(received != null);
    defer allocator.free(received.?.payload);
    try std.testing.expectEqual(size, received.?.payload.len);
    try std.testing.expectEqual(@as(u8, 0xCD), received.?.payload[size - 1]);
    try std.testing.expectEqual(@as(u8, 1), received.?.payload[1]);
    try std.testing.expectEqual(@as(usize, 0), reader.arena.items.len);
    try std.testing.expect(p1.local_bus.?.published > 0);
}

test "typed writer publishes through a zero-copy loan" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-typed-zc-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);

    const ZcSample = struct { id: u32, blob: [8192]u8 };
    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 154,
        .name = "typed-zc-writer",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 154,
        .name = "typed-zc-reader",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    var writer = try ddsz.TypedWriter(ZcSample).init(&p1, "ddsz/typed-zc", "ZcSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer writer.deinit();
    var reader = try ddsz.TypedReader(ZcSample).init(&p2, "ddsz/typed-zc", "ZcSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    defer reader.deinit();

    const match_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.local.matched.items.len > 0 and reader.local.matched.items.len > 0) break;
    }
    try std.testing.expect(writer.local.matched.items.len > 0);

    var value: ZcSample = undefined;
    value.id = 0x12345678;
    @memset(&value.blob, 0x5A);
    try writer.write(value);

    var got: ZcSample = undefined;
    var ok = false;
    const deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (!ok and types.monotonicNanos() < deadline) {
        try p1.step(1);
        try p2.step(1);
        ok = try reader.take(&got);
    }
    try std.testing.expect(ok);
    try std.testing.expectEqual(value.id, got.id);
    try std.testing.expectEqual(@as(u8, 0x5A), got.blob[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), got.blob[8191]);
    // The typed writer serialized directly into a shared block.
    try std.testing.expect(p1.local_bus.?.loans_published > 0);
    // The reader queued the block instead of copying it into the arena.
    try std.testing.expectEqual(@as(usize, 0), reader.local.arena.items.len);
}

test "local IPC wakes an idle reactor" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-local-wake-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);

    var p1 = try ddsz.Participant.init(allocator, .{
        .domain_id = 151,
        .name = "local-ipc-wake-writer",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 500,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(allocator, .{
        .domain_id = 151,
        .name = "local-ipc-wake-reader",
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .announce_interval_ms = 500,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try pumpUntilDiscovered(&p1, &p2, 3000);
    const writer = try p1.createWriter("ddsz/local-ipc-wake", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("ddsz/local-ipc-wake", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try pumpUntilMatched(writer, reader, &p1, &p2, 3000);

    try p1.start();
    defer p1.stop();
    try p2.start();
    defer p2.stop();

    // Let the writer discover the reader's wake registration and the reactor
    // settle into its idle wait; without the wake channel delivery would wait
    // for the 50 ms poll timeout.
    ddsz.transport.sleepMs(250);

    const payload = try makePayload(allocator, 0xCAFEBABE);
    defer allocator.free(payload);
    const started = types.monotonicNanos();
    try writer.write(payload);

    var got: ?ddsz.dds.participant.ReceivedSample = null;
    const deadline = started + 2 * std.time.ns_per_s;
    while (got == null and types.monotonicNanos() < deadline) {
        got = reader.take(allocator);
        if (got == null) std.atomic.spinLoopHint();
    }
    try std.testing.expect(got != null);
    defer allocator.free(got.?.payload);
    const elapsed_ns = types.monotonicNanos() - started;
    try std.testing.expect(elapsed_ns < 20 * std.time.ns_per_ms);
}
