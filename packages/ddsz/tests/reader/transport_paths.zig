//! Same-host delivery through the public DDS participant APIs.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;
const cdr = ddsz.cdr;
const integration = @import("../integration.zig");
const pumpUntilDiscovered = integration.pumpUntilDiscovered;
const pumpUntilMatched = integration.pumpUntilMatched;
const makePayload = integration.makePayload;
const decodePayload = integration.decodePayload;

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
