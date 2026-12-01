//! Timed repairs retain complete payload protection and original source time.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const endpoint = @import("../security_endpoint.zig");
const crypto = @import("../security.zig");

const timestamp: types.Timestamp = .{ .seconds = 123, .fraction = 456 };
const Ciphertext = struct {
    bytes: [4096]u8 = [_]u8{0} ** 4096,
    size: usize = 0,
    received: u32 = 0,
};

const CollectMode = enum { all, skip_first, only_first };

fn collect(socket: transport.Socket, cipher: *Ciphertext, mode: CollectMode) !bool {
    var buffer: [4096]u8 = undefined;
    while (try socket.recvFrom(&buffer, null)) |n| {
        var message = try wire.Message.parse(buffer[0..n]);
        var source_time: ?types.Timestamp = null;
        while (try message.next()) |sub| {
            if (sub.kind == .info_ts) source_time = (try wire.InfoTimestampView.parse(sub)).timestamp;
            if (sub.kind != .data_frag) continue;
            const data = try wire.DataFragView.parse(sub);
            try std.testing.expectEqual(@as(i64, 1), data.sn.toI64());
            try std.testing.expectEqual(@as(u16, 1024), data.fragment_size);
            try std.testing.expectEqual(@as(u16, 1), data.fragments_in_submessage);
            try std.testing.expectEqual(timestamp, source_time.?);
            cipher.size = data.sample_size;
            try std.testing.expect(cipher.size <= cipher.bytes.len);
            if (mode == .skip_first and data.fragment_start == 1) continue;
            if (mode == .only_first and data.fragment_start != 1) continue;
            const offset = @as(usize, data.fragment_start - 1) * data.fragment_size;
            const len = @min(@as(usize, data.fragment_size), cipher.size - offset);
            @memcpy(cipher.bytes[offset .. offset + len], data.payload[0..len]);
            cipher.received |= @as(u32, 1) << @intCast(data.fragment_start - 1);
        }
    }
    // A 2048-byte plaintext gains a crypto header/footer, requiring 3 fragments.
    return cipher.received == 0b111;
}

fn decode(cipher: *const Ciphertext, key: *const endpoint.KeyMaterial, payload: []const u8) !void {
    const plain = try endpoint.decodePayloadWithKeyMaterial(std.testing.allocator, key, cipher.bytes[0..cipher.size]);
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualSlices(u8, payload, plain);
}

pub fn verify(comptime Participant: type, comptime handle: anytype, comptime ack: anytype) !void {
    return verifyCommon(Participant, handle, ack, false, false, null);
}

pub fn verifyComplementaryLoss(comptime Participant: type, comptime handle: anytype, comptime ack: anytype) !void {
    return verifyCommon(Participant, handle, ack, true, false, null);
}

pub fn verifyAckRepair(comptime Participant: type, comptime handle: anytype, comptime resend: anytype, comptime ack: anytype) !void {
    return verifyCommon(Participant, handle, ack, true, true, resend);
}

fn verifyCommon(comptime Participant: type, comptime handle: anytype, comptime ack: anytype, comptime complementary_loss: bool, comptime ack_repair: bool, comptime resend: anytype) !void {
    var socket = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer socket.close();
    var bound: std.os.linux.sockaddr.in = undefined;
    var bound_len: std.os.linux.socklen_t = @sizeOf(@TypeOf(bound));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(socket.fd, @ptrCast(&bound), &bound_len)));
    const dest = transport.Address.v4(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, bound.port));
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 224,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
        .fragment_size = 1024,
        .max_datagram_bytes = if (ack_repair) 1120 else 32000,
    });
    defer participant.deinit();
    try participant.step(0);
    const writer = try participant.createWriter("ddsz/protected-repair", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable }, .durability = .{ .kind = .transient_local } },
    });
    var prng = std.Random.DefaultPrng.init(0x753);
    writer.security = endpoint.WriterState.init(prng.random(), 41, null, .aes256_gcm);
    const payload = [_]u8{0x36} ** 2048;
    try writer.writeWithParams(&payload, .{ .source_timestamp = timestamp });
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x42} ** 12 };
    const reader_guid = types.Guid.init(prefix, types.EntityId.fromU32(0x00000104));
    const locator = types.Locator.udpV4(dest.ip, dest.port);
    try participant.remote_endpoints.put(std.testing.allocator, reader_guid, .{
        .guid = reader_guid,
        .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
        .kind = .reader,
        .topic_name = try std.testing.allocator.dupe(u8, "ddsz/protected-repair"),
        .type_name = try std.testing.allocator.dupe(u8, "Raw"),
        .reliability = .reliable,
        .durability = .volatile_,
        .history_depth = 1,
        .unicast = locator,
    });
    try writer.matched.append(std.testing.allocator, .{ .guid = reader_guid, .locator = locator, .reliable = true, .protected = true });
    var missing: types.FragmentNumberSet = .{ .base = 1 };
    missing.add(2);
    handle(&participant, .{ .reader_id = reader_guid.entity, .writer_id = writer.guid.entity, .sn = types.SequenceNumber.fromI64(1), .fragment_set = missing, .count = 1 }, dest, prefix);
    var initial: Ciphertext = .{};
    const initial_complete = try collect(socket, &initial, if (complementary_loss) .skip_first else .all);
    if (complementary_loss) {
        try std.testing.expect(!initial_complete);
        try std.testing.expectEqual(@as(u32, 0b110), initial.received);
    } else {
        try std.testing.expect(initial_complete);
        try decode(&initial, &writer.security.?.payload, &payload);
    }
    var retry: Ciphertext = if (complementary_loss) initial else .{};
    if (ack_repair) try resend(&participant, writer, dest, prefix, reader_guid.entity, writer.historySlice(), true);
    const deadline = types.monotonicNanos() + 40 * std.time.ns_per_ms;
    while (!try collect(socket, &retry, if (complementary_loss) .only_first else .all) and types.monotonicNanos() < deadline) try participant.step(20);
    try std.testing.expectEqual(@as(u32, 0b111), retry.received);
    try decode(&retry, &writer.security.?.payload, &payload);
    if (!complementary_loss) try std.testing.expectEqualSlices(u8, initial.bytes[0..initial.size], retry.bytes[0..retry.size]);
    const received = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(2));
    ack(&participant, .{ .reader_id = reader_guid.entity, .writer_id = writer.guid.entity, .sn_set = received, .count = 2 }, dest, prefix);
    var after_ack: Ciphertext = .{};
    const ack_deadline = types.monotonicNanos() + 25 * std.time.ns_per_ms;
    while (types.monotonicNanos() < ack_deadline) {
        try participant.step(10);
        _ = try collect(socket, &after_ack, .all);
    }
    try std.testing.expectEqual(@as(u32, 0), after_ack.received);
}

pub fn verifyConcurrentPayloads(comptime Participant: type, comptime encode: anytype) !void {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 225,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const writer = try participant.createWriter("ddsz/concurrent-payload", "Raw", .{});
    var prng = std.Random.DefaultPrng.init(0x754);
    writer.security = endpoint.WriterState.init(prng.random(), 51, null, .aes256_gcm);
    const initial_nonce = writer.security.?.payload_ctx.?.iv_suffix;
    const thread_count = 4;
    const per_thread = 64;
    const total = thread_count * per_thread;
    const Context = struct {
        participant: *Participant,
        writer: @TypeOf(writer),
        nonces: *[total]u64,
        start: *std.atomic.Value(bool),
        failed: *std.atomic.Value(bool),
        offset: usize,

        fn run(context: *@This()) void {
            while (!context.start.load(.acquire)) std.atomic.spinLoopHint();
            const payload = [_]u8{0x73} ** 32;
            for (context.offset..context.offset + per_thread) |i| {
                const encoded = encode(context.participant, context.writer, &payload, true) catch {
                    context.failed.store(true, .release);
                    return;
                };
                defer if (encoded.owned) |bytes| context.participant.gpa.free(bytes);
                const header = crypto.CryptoHeader.decode(encoded.bytes[0..crypto.crypto_header_size]) catch {
                    context.failed.store(true, .release);
                    return;
                };
                context.nonces[i] = std.mem.readInt(u64, header.iv[4..12], .big);
            }
        }
    };
    var nonces: [total]u64 = undefined;
    var start = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var contexts: [thread_count]Context = undefined;
    var threads: [thread_count]std.Thread = undefined;
    var started: usize = 0;
    errdefer {
        start.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&contexts, 0..) |*context, i| {
        context.* = .{ .participant = &participant, .writer = writer, .nonces = &nonces, .start = &start, .failed = &failed, .offset = i * per_thread };
        threads[i] = try std.Thread.spawn(.{}, Context.run, .{context});
        started += 1;
    }
    start.store(true, .release);
    for (threads) |thread| thread.join();
    started = 0;
    try std.testing.expect(!failed.load(.acquire));
    var seen = [_]bool{false} ** total;
    for (nonces) |nonce| {
        const delta = nonce -% initial_nonce;
        try std.testing.expect(delta > 0 and delta <= total);
        const index: usize = @intCast(delta - 1);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
    }
    try std.testing.expectEqual(initial_nonce +% total, writer.security.?.payload_ctx.?.iv_suffix);
}
