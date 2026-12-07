const std = @import("std");
const d = @import("ddsz");
const clock = d.rtps.types;
const View = struct { seq: u64, sent_ns: u64, data: []const u8 };
fn now() u64 {
    return @intCast(clock.monotonicNanos());
}
fn frame(buffer: []u8, seq: u64, stamp: u64) void {
    @memcpy(buffer[0..4], &[_]u8{ 0, 7, 0, 0 });
    std.mem.writeInt(u64, buffer[4..12], seq, .little);
    std.mem.writeInt(u64, buffer[12..20], stamp, .little);
    std.mem.writeInt(u32, buffer[20..24], @intCast(buffer.len - 24), .little);
}
fn decode(bytes: []const u8, expected: []const u8) !View {
    if (bytes.len != 24 + expected.len or !std.mem.eql(u8, bytes[0..4], &.{ 0, 7, 0, 0 })) return error.BadFrame;
    if (std.mem.readInt(u32, bytes[20..24], .little) != expected.len or !std.mem.eql(u8, bytes[24..], expected)) return error.BadPayload;
    return .{ .seq = std.mem.readInt(u64, bytes[4..12], .little), .sent_ns = std.mem.readInt(u64, bytes[12..20], .little), .data = bytes[24..] };
}
pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const role = args.next() orelse return error.Arguments;
    if (std.mem.eql(u8, role, "--build-info")) {
        std.debug.print("{{\"adapter_mode\":\"{s}\",\"library_mode\":\"{s}\",\"zig_version\":\"{s}\"}}\n", .{
            @tagName(@import("builtin").mode),
            @tagName(@import("bench_build_options").library_optimize),
            @import("builtin").zig_version_string,
        });
        return;
    }
    const domain = try std.fmt.parseInt(u32, args.next() orelse return error.Arguments, 10);
    const count = try std.fmt.parseInt(u64, args.next() orelse return error.Arguments, 10);
    const size = try std.fmt.parseInt(usize, args.next() orelse return error.Arguments, 10);
    const reliable = std.mem.eql(u8, args.next() orelse return error.Arguments, "1");
    const batched = std.mem.eql(u8, args.next() orelse return error.Arguments, "1");
    const timeout = (try std.fmt.parseInt(u64, args.next() orelse return error.Arguments, 10)) * std.time.ns_per_s;
    const drop_every_n = try std.fmt.parseInt(u32, args.next() orelse "0", 10);
    const debug_packets = std.mem.eql(u8, args.next() orelse "0", "1");
    const relay_port = try std.fmt.parseInt(u16, args.next() orelse "0", 10);
    if (count == 0 or size == 0 or size > 1024 * 1024) return error.Arguments;
    const ping = std.mem.eql(u8, role, "ping");
    const pong = std.mem.eql(u8, role, "pong");
    const pub_role = std.mem.eql(u8, role, "pub");
    const sub = std.mem.eql(u8, role, "sub");
    const app_poll_override: ?bool = if (init.environ_map.get("DDSZ_BENCH_APP_POLL")) |value| std.mem.eql(u8, value, "1") else null;
    const spin_us = if (init.environ_map.get("DDSZ_BENCH_SPIN_US")) |value| try std.fmt.parseInt(u64, value, 10) else 200;
    const ack_us = if (init.environ_map.get("DDSZ_BENCH_ACK_US")) |value| try std.fmt.parseInt(u64, value, 10) else 1000;
    const rcvbuf = if (init.environ_map.get("DDSZ_BENCH_RCVBUF")) |value| try std.fmt.parseInt(u32, value, 10) else 4 * 1024 * 1024;
    // Multi-writer runs give each process a disjoint sequence range and a
    // shared total so the single reader can validate the whole stream.
    const seq_base = if (init.environ_map.get("DDSZ_BENCH_SEQ_BASE")) |value| try std.fmt.parseInt(u64, value, 10) else 0;
    const total = if (init.environ_map.get("DDSZ_BENCH_TOTAL")) |value| try std.fmt.parseInt(u64, value, 10) else count;
    const multi_writer = if (init.environ_map.get("DDSZ_BENCH_MULTI_WRITERS")) |value| std.mem.eql(u8, value, "1") else false;
    // Cross-process start barrier: CLOCK_MONOTONIC is system-wide, so every
    // writer can wait for the same instant before the first write.
    const start_at_ns = if (init.environ_map.get("DDSZ_BENCH_START_NS")) |value| try std.fmt.parseInt(i64, value, 10) else 0;
    const keep_last = if (init.environ_map.get("DDSZ_BENCH_KEEP_LAST")) |value| std.mem.eql(u8, value, "1") else false;
    if (!ping and !pong and !pub_role and !sub) return error.Arguments;
    if (relay_port != 0 and !sub) return error.Arguments;
    const allocator = std.heap.smp_allocator;
    var participant = try d.Participant.init(allocator, .{
        .domain_id = domain,
        .participant_id = if (init.environ_map.get("DDSZ_BENCH_PARTICIPANT_ID")) |value| try std.fmt.parseInt(u16, value, 10) else if (pub_role or ping) 0 else 1,
        .interface_ip = .{ 127, 0, 0, 1 },
        .receive_buffer_bytes = rcvbuf,
        .max_datagram_bytes = 32768,
        .fragment_size = 31000,
        .spin_us = spin_us,
        .ack_interval_us = ack_us,
        .app_thread_data_poll = app_poll_override orelse true,
        // Also exercises negotiation against SDK peers without this IPC path.
        .local_ipc = if (init.environ_map.get("DDSZ_BENCH_LOCAL_IPC")) |value| std.mem.eql(u8, value, "1") else false,
        .local_ipc_lean = if (init.environ_map.get("DDSZ_BENCH_LEAN")) |value| std.mem.eql(u8, value, "1") else false,
        .local_ipc_registry_dir = init.environ_map.get("DDSZ_BENCH_IPC_REGISTRY"),
        .local_ipc_max_payload = if (init.environ_map.get("DDSZ_BENCH_IPC_PAYLOAD")) |value| try std.fmt.parseInt(u32, value, 10) else 64 * 1024,
        .local_ipc_grow = if (init.environ_map.get("DDSZ_BENCH_GROW")) |value| std.mem.eql(u8, value, "1") else false,
        .drop_every_n = drop_every_n,
        .debug_packets = debug_packets,
    });
    defer participant.deinit();
    const app_poll = participant.config.app_thread_data_poll;
    // Benchmark-only routing: sockets are already bound. Advertise the relay
    // while retaining the actual receive port; production config is unchanged.
    if (relay_port != 0) participant.ports.unicast_user = relay_port;
    try participant.start();
    defer participant.stop();
    const reliability: d.dds.qos.ReliabilityKind = if (reliable) .reliable else .best_effort;
    const out_topic = if (ping) "protocol/ping" else if (pong) "protocol/pong" else "protocol/data";
    const in_topic = if (ping) "protocol/pong" else if (pong) "protocol/ping" else "protocol/data";
    const writer = if (!sub) try participant.createWriter(out_topic, "protocol::Frame", .{ .qos = .{
        .reliability = .{ .kind = reliability, .max_blocking_time = clock.Duration.fromMillis(10000) },
        .history = if (keep_last) .{ .kind = .keep_last, .depth = 1 } else .{ .kind = .keep_all },
        .resource_limits = .{ .max_samples = 32768, .max_samples_per_instance = 32768, .max_instances = 1 },
        .data_representation = 2,
    } }) else null;
    const reader = if (!pub_role) try participant.createReader(in_topic, "protocol::Frame", .{ .qos = .{
        .reliability = .{ .kind = reliability },
        .history = if (keep_last) .{ .kind = .keep_last, .depth = 1 } else .{ .kind = .keep_all },
        .resource_limits = .{ .max_samples = 32768, .max_samples_per_instance = 32768, .max_instances = 1 },
        .data_representation = 2,
    } }) else null;
    const expected = try allocator.alloc(u8, size);
    defer allocator.free(expected);
    for (expected, 0..) |*byte, i| byte.* = @truncate(i *% 131 +% 17);
    const receive_buffer = try allocator.alloc(u8, 24 + size);
    defer allocator.free(receive_buffer);
    const batch: usize = if (batched and pub_role) 32 else 1;
    const buffers = try allocator.alloc(u8, batch * (24 + size));
    defer allocator.free(buffers);
    const slices = try allocator.alloc([]const u8, batch);
    defer allocator.free(slices);
    for (slices, 0..) |*slice, i| {
        const bytes = buffers[i * (24 + size) ..][0 .. 24 + size];
        @memcpy(bytes[24..], expected);
        slice.* = bytes;
    }
    std.debug.print("{{\"ready\":true,\"engine\":\"ddsz\",\"role\":\"{s}\",\"drop_every_n\":{d},\"app_thread_data_poll\":{}}}\n", .{ role, drop_every_n, app_poll });
    const setup_deadline = now() + timeout;
    while ((if (writer) |w| blk: {
        participant.mutex.lock();
        const n = w.matched.items.len;
        const expected_matches = if (init.environ_map.get("DDSZ_BENCH_EXPECT_MATCHES")) |value| try std.fmt.parseInt(usize, value, 10) else 1;
        participant.mutex.unlock();
        break :blk n < expected_matches;
    } else false) or (if (reader) |r| r.matchedCount() == 0 else false)) {
        if (now() > setup_deadline) return error.MatchTimeout;
        d.transport.sleepMs(1);
    }
    if (relay_port != 0) {
        {
            participant.mutex.lock();
            defer participant.mutex.unlock();
            // Send feedback through the same relay so it can record real wire
            // serials. The SDK adapter listens at its standard participant-0 port.
            var endpoints = participant.remote_endpoints.valueIterator();
            while (endpoints.next()) |endpoint| {
                if (endpoint.kind == .writer and std.mem.eql(u8, endpoint.topic_name, in_topic))
                    endpoint.unicast = clock.Locator.udpV4(.{ 127, 0, 0, 1 }, relay_port);
            }
        }
        try participant.user_uc.sendTo(d.transport.Address.v4(.{ 127, 0, 0, 1 }, relay_port), "DDSZ_RELAY_READY_V1");
    }
    // Benchmark-only: stop the reactor after matching so the application
    // thread owns both reception and consumption (diagnostic for contention).
    const solo = if (init.environ_map.get("DDSZ_BENCH_SOLO")) |value| std.mem.eql(u8, value, "1") else false;
    if (solo) participant.stop();
    if (ping) {
        const rtts = try allocator.alloc(u64, @intCast(count));
        defer allocator.free(rtts);
        for (0..count + 500) |i| {
            const start = now();
            frame(buffers, i, start);
            try writer.?.writeBatch(slices);
            var spins: u32 = 0;
            while (true) {
                if (reader.?.takeInto(receive_buffer)) |sample| {
                    const value = try decode(sample.payload, expected);
                    if (value.seq != i or value.sent_ns != start) return error.StaleReply;
                    break;
                }
                spins +%= 1;
                if ((spins & 255) == 0 and now() - start > timeout) return error.ReplyTimeout;
                std.atomic.spinLoopHint();
            }
            if (i >= 500) rtts[i - 500] = now() - start;
        }
        std.mem.sort(u64, rtts, {}, std.sort.asc(u64));
        std.debug.print("{{\"engine\":\"ddsz\",\"role\":\"ping\",\"count\":{d},\"bytes\":{d},\"reliable\":{},\"p50_ns\":{d},\"p99_ns\":{d},\"wrong\":0,\"app_thread_data_poll\":{},\"app_polled_datagrams\":{d}}}\n", .{ count, size, reliable, rtts[rtts.len / 2], rtts[rtts.len * 99 / 100], app_poll, participant.appPolledDatagrams() });
    } else if (pong) {
        var received: u64 = 0;
        var deadline = now() + timeout;
        var spins: u32 = 0;
        while (received < count + 500) {
            if (reader.?.takeInto(receive_buffer)) |sample| {
                const value = try decode(sample.payload, expected);
                if (value.seq != received) return error.PongSequence;
                try writer.?.writeBatch(&.{sample.payload});
                received += 1;
                deadline = now() + timeout;
            } else {
                spins +%= 1;
                if ((spins & 255) == 0 and now() > deadline) return error.PongTimeout;
                std.atomic.spinLoopHint();
            }
        }
        std.debug.print("{{\"engine\":\"ddsz\",\"role\":\"pong\",\"received\":{d},\"wrong\":0,\"app_thread_data_poll\":{},\"app_polled_datagrams\":{d}}}\n", .{ received, app_poll, participant.appPolledDatagrams() });
        if (init.environ_map.get("DDSZ_BENCH_HOLD_PONG") != null) {
            var input_buffer: [1]u8 = undefined;
            var input = std.Io.File.stdin().readerStreaming(init.io, &input_buffer);
            _ = input.interface.takeByte() catch |err| switch (err) {
                error.EndOfStream => 0,
                else => return err,
            };
        }
    } else if (pub_role) {
        if (start_at_ns != 0) while (@as(i64, @intCast(now())) < start_at_ns) std.atomic.spinLoopHint();
        const start = now();
        var sent: u64 = 0;
        while (sent < count) {
            const n: usize = @intCast(@min(batch, count - sent));
            for (0..n) |i| frame(@constCast(slices[i]), seq_base + sent + i, start);
            try writer.?.writeBatch(slices[0..n]);
            sent += n;
        }
        const elapsed = now() - start;
        if (reliable and !try writer.?.waitForAcknowledgments(10000)) return error.AcknowledgmentTimeout;
        for (0..if (reliable) @as(usize, 1) else 10) |_| {
            frame(@constCast(slices[0]), std.math.maxInt(u64), total);
            try writer.?.writeBatch(slices[0..1]);
            d.transport.sleepMs(10);
        }
        if (reliable and !try writer.?.waitForAcknowledgments(10000)) return error.EndAcknowledgmentTimeout;
        std.debug.print("{{\"engine\":\"ddsz\",\"role\":\"pub\",\"written\":{d},\"bytes\":{d},\"write_ns\":{d},\"acked\":true,\"errors\":0,\"app_thread_data_poll\":{}}}\n", .{ count, size, elapsed, app_poll });
    } else {
        const seen = try allocator.alloc(u64, @intCast((count + 63) / 64));
        defer allocator.free(seen);
        @memset(seen, 0);
        var received: u64 = 0;
        var duplicates: u64 = 0;
        var late: u64 = 0;
        var last_seq: u64 = 0;
        var start: u64 = 0;
        var last: u64 = 0;
        var ended: u64 = 0;
        var spins: u32 = 0;
        const deadline = now() + timeout;
        while (true) {
            if (reader.?.takeInto(receive_buffer)) |sample| {
                const value = try decode(sample.payload, expected);
                if (value.seq == std.math.maxInt(u64)) {
                    if (value.sent_ns != total) return error.EndCount;
                    if (ended == 0) ended = now();
                } else {
                    if (value.seq >= count or value.sent_ns == 0) return error.SampleIdentity;
                    const index: usize = @intCast(value.seq / 64);
                    const mask = @as(u64, 1) << @intCast(value.seq % 64);
                    if ((seen[index] & mask) != 0) duplicates += 1 else {
                        seen[index] |= mask;
                        received += 1;
                        if (received > 1 and value.seq < last_seq) late += 1;
                        last_seq = value.seq;
                        if (start == 0) start = if (multi_writer) now() else value.sent_ns;
                        if (!multi_writer and start != value.sent_ns) return error.StartMismatch;
                        last = now();
                    }
                }
            } else {
                spins +%= 1;
                if ((spins & 255) == 0) {
                    const time = now();
                    if ((ended != 0 and time - ended > 500000000) or time > deadline) break;
                }
                std.atomic.spinLoopHint();
            }
            if (!reliable and received == count and ended != 0) break;
        }
        if (start == 0 or ended == 0 or last <= start) {
            std.debug.print("incomplete measurement: received={d} end_marker={}\n", .{ received, ended != 0 });
            return error.IncompleteMeasurement;
        }
        participant.mutex.lock();
        const queue_peak = reader.?.queue_peak;
        const rejected = reader.?.sample_rejected;
        participant.mutex.unlock();
        std.debug.print("{{\"engine\":\"ddsz\",\"role\":\"sub\",\"received\":{d},\"lost\":{d},\"duplicates\":{d},\"late\":{d},\"wrong\":0,\"elapsed_ns\":{d},\"bytes\":{d},\"app_thread_data_poll\":{},\"app_polled_datagrams\":{d},\"queue_peak\":{d},\"sample_rejected\":{d}}}\n", .{ received, count - received, duplicates, late, last - start, size, app_poll, participant.appPolledDatagrams(), queue_peak, rejected });
        if (reliable and received != count) return error.IncompleteReliableDelivery;
    }
}
