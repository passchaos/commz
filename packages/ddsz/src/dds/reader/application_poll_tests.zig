//! Real UDP regressions for optional nonblocking reader reception.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const sedp = @import("../../discovery/sedp.zig");
const transport = @import("../../transport/socket.zig");

pub const Mode = enum { take, into, small_buffer, disabled, concurrent, adaptive, ipv6, control_deadline, reactor_resume };
const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x75} ** 12 };
const writer = types.Guid.init(prefix, types.EntityId.userWriter(1, false));
const loopback6 = [_]u8{0} ** 15 ++ [_]u8{1};

fn address(socket: transport.Socket) !transport.Address {
    var storage: std.os.linux.sockaddr.storage = undefined;
    var len: std.os.linux.socklen_t = @sizeOf(@TypeOf(storage));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(socket.fd, @ptrCast(&storage), &len)));
    return transport.fromSockaddr(&storage);
}

fn send(socket: transport.Socket, destination: transport.Address, reader_prefix: types.GuidPrefix, reader: types.EntityId, sn: u8) !void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    var builder = try wire.Builder.init(std.testing.allocator, &bytes, prefix, .little);
    try builder.addInfoDst(reader_prefix);
    var payload: [16]u8 = undefined;
    @memset(&payload, sn);
    try builder.addData(reader, writer.entity, types.SequenceNumber.fromI64(sn), null, &payload, false);
    try socket.sendTo(destination, bytes.items);
}

fn readable(socket: transport.Socket) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = socket.fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&fds, 0) catch 0) != 0;
}

pub fn verify(comptime Participant: type, comptime announce: anytype, comptime mode: Mode) !void {
    const family: transport.Address.Family = if (mode == .ipv6) .v6 else .v4;
    var sender = try transport.Socket.open(.{ .family = family, .ip = .{ 127, 0, 0, 1 }, .ip6 = loopback6, .port = 0 }, .{ .family = family });
    defer sender.close();
    const source = try address(sender);
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 180,
        .interface_ip = .{ 127, 0, 0, 1 },
        .interface_ip_v6 = if (mode == .ipv6) loopback6 else null,
        .app_thread_data_poll = mode != .disabled,
        .ack_interval_us = if (mode == .control_deadline) 1_000_000 else 1000,
    });
    defer participant.deinit();
    const reader = try participant.createReader("ddsz/application-polling", "Raw", .{
        .qos = .{
            .reliability = .{ .kind = if (mode == .control_deadline) .reliable else .best_effort },
            .history = .{ .kind = .keep_all },
            .resource_limits = .{ .max_samples = 256, .max_samples_per_instance = 256, .max_instances = 1 },
        },
    });
    const socket = if (mode == .ipv6) participant.user_uc6 else participant.user_uc;
    const destination = try address(socket);
    var announcement: std.ArrayList(u8) = .empty;
    defer announcement.deinit(std.testing.allocator);
    try sedp.writeEndpointData(std.testing.allocator, &announcement, .{
        .guid = writer,
        .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/application-polling",
        .type_name = "Raw",
        .qos = .{ .reliability = .{ .kind = if (mode == .control_deadline) .reliable else .best_effort } },
        .unicast_locator = if (family == .v6) types.Locator.udpV6(source.ip6, source.port) else types.Locator.udpV4(source.ip, source.port),
    });
    announce(&participant, wire.DataView{
        .flags = wire.Flag.endian | wire.Flag.data,
        .endian = .little,
        .reader_id = types.EntityId.sedp_publications_reader,
        .writer_id = types.EntityId.sedp_publications_writer,
        .sn = types.SequenceNumber.fromI64(1),
        .inline_qos = null,
        .payload = announcement.items,
    }, source, prefix);
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
    var buffer: [64]u8 = undefined;

    if (mode == .reactor_resume) {
        // Remove setup traffic so it cannot wake the reactor instead of the
        // lease transition. A controlled future timestamp keeps the lease
        // unexpired during the first blocking call even on a loaded host.
        for ([_]transport.Socket{ participant.meta_uc, participant.meta_mc, participant.meta_uc6, participant.meta_mc6, participant.user_mc, participant.user_mc6 }) |meta| {
            if (meta.fd < 0) continue;
            while (try meta.recvFrom(participant.recv_bufs[0].data, null) != null) {}
        }
        const wake = transport.Socket{ .fd = participant.wake_fd };
        while (readable(wake)) {
            var count: u64 = 0;
            _ = std.posix.read(wake.fd, std.mem.asBytes(&count)) catch break;
        }
        try send(sender, destination, participant.guid_prefix, reader.guid.entity, 1);
        const start = types.monotonicNanos();
        participant.application_poll.last_ns.store(start + 50 * std.time.ns_per_ms, .monotonic);
        while (!reader.queue_nonempty.load(.acquire) and types.monotonicNanos() - start < 200 * std.time.ns_per_ms) {
            try participant.step(1000);
        }
        try std.testing.expect(types.monotonicNanos() - start < 200 * std.time.ns_per_ms);
        try std.testing.expect(reader.queue_nonempty.load(.acquire));
        try std.testing.expectEqual(@as(u64, 0), participant.appPolledDatagrams());
        const sample = reader.takeInto(&buffer) orelse return error.ReactorDidNotResume;
        try std.testing.expectEqualSlices(u8, &([_]u8{1} ** 16), sample.payload);
        return;
    }

    if (mode == .control_deadline) {
        const endpoint = participant.remote_endpoints.getPtr(writer).?;
        endpoint.last_ack_ns = types.monotonicNanos();
        (try endpoint.ensureRx(std.testing.allocator)).highest = 1;
        // Model an already-active receiver without an activation wakeup.
        // A new control deadline must independently wake the reactor.
        participant.application_poll.last_ns.store(std.math.maxInt(i64), .monotonic);
        const wake = transport.Socket{ .fd = participant.wake_fd };
        while (readable(wake)) {
            var count: u64 = 0;
            _ = std.posix.read(wake.fd, std.mem.asBytes(&count)) catch break;
        }
        try send(sender, destination, participant.guid_prefix, reader.guid.entity, 1);
        try std.testing.expect(participant.pollUserData());
        try std.testing.expect(endpoint.pending_ack_ns != 0);
        try std.testing.expect(readable(wake));
        const sample = reader.takeInto(&buffer) orelse return error.NonblockingReceiveMissing;
        try std.testing.expectEqualSlices(u8, &([_]u8{1} ** 16), sample.payload);
        return;
    }

    if (mode == .adaptive) {
        for (1..96) |sn| try send(sender, destination, participant.guid_prefix, reader.guid.entity, @intCast(sn));
        for ([_]u64{ 1, 2, 4, 8, 16, 32, 32 }) |expected| {
            const prior = participant.appPolledDatagrams();
            try std.testing.expect(participant.pollUserData());
            try std.testing.expectEqual(expected, participant.appPolledDatagrams() - prior);
        }
        try std.testing.expect(!participant.pollUserData());
        for (96..99) |sn| try send(sender, destination, participant.guid_prefix, reader.guid.entity, @intCast(sn));
        const prior = participant.appPolledDatagrams();
        try std.testing.expect(participant.pollUserData());
        try std.testing.expectEqual(@as(u64, 1), participant.appPolledDatagrams() - prior);
        try std.testing.expect(participant.pollUserData());
        try std.testing.expectEqual(@as(u64, 3), participant.appPolledDatagrams() - prior);
        for (1..99) |sn| {
            const sample = reader.takeInto(&buffer) orelse return error.MissingQueuedSample;
            try std.testing.expectEqual(@as(i64, @intCast(sn)), sample.sn.toI64());
            var expected: [16]u8 = undefined;
            @memset(&expected, @intCast(sn));
            try std.testing.expectEqualSlices(u8, &expected, sample.payload);
        }
        try std.testing.expectEqual(@as(u64, 0), reader.sample_rejected);
        return;
    }

    try send(sender, destination, participant.guid_prefix, reader.guid.entity, 1);
    if (mode == .concurrent) {
        if (@import("builtin").single_threaded) return error.SkipZigTest;
        const Probe = struct {
            got: bool = false,
            done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            fn run(p: *Participant, result: *@This()) void {
                result.got = p.pollUserData();
                result.done.store(true, .release);
            }
        };
        var first: Probe = .{};
        var second: Probe = .{};
        participant.mutex.lock();
        var held = true;
        defer if (held) participant.mutex.unlock();
        const first_thread = try std.Thread.spawn(.{}, Probe.run, .{ &participant, &first });
        var first_joined = false;
        defer if (!first_joined) {
            if (held) {
                participant.mutex.unlock();
                held = false;
            }
            first_thread.join();
        };
        var deadline = types.monotonicNanos() + std.time.ns_per_s;
        while (readable(socket) and types.monotonicNanos() < deadline) std.atomic.spinLoopHint();
        try std.testing.expect(!readable(socket));
        try send(sender, destination, participant.guid_prefix, reader.guid.entity, 2);
        const second_thread = try std.Thread.spawn(.{}, Probe.run, .{ &participant, &second });
        var second_joined = false;
        defer if (!second_joined) {
            if (held) {
                participant.mutex.unlock();
                held = false;
            }
            second_thread.join();
        };
        deadline = types.monotonicNanos() + std.time.ns_per_s;
        while (!second.done.load(.acquire) and readable(socket) and types.monotonicNanos() < deadline) std.atomic.spinLoopHint();
        participant.mutex.unlock();
        held = false;
        first_thread.join();
        first_joined = true;
        second_thread.join();
        second_joined = true;
        try std.testing.expect(first.got);
        if (!second.got) try std.testing.expect(participant.pollUserData());
        for (1..3) |sn| {
            const sample = reader.takeInto(&buffer) orelse return error.MissingConcurrentSample;
            var expected: [16]u8 = undefined;
            @memset(&expected, @intCast(sn));
            try std.testing.expectEqualSlices(u8, &expected, sample.payload);
        }
        try std.testing.expect(!second.got);
        return;
    }

    if (mode == .disabled) {
        try std.testing.expect(reader.takeInto(&buffer) == null);
        try std.testing.expectEqual(@as(u64, 0), participant.appPolledDatagrams());
        try participant.step(0);
    } else if (mode == .small_buffer) {
        try std.testing.expect(reader.takeInto(buffer[0..8]) == null);
        try std.testing.expectEqual(@as(u64, 1), participant.appPolledDatagrams());
    }
    if (mode == .take) {
        const sample = reader.take(std.testing.allocator) orelse return error.NonblockingReceiveMissing;
        defer std.testing.allocator.free(sample.payload);
        try std.testing.expectEqualSlices(u8, &([_]u8{1} ** 16), sample.payload);
    } else {
        const sample = reader.takeInto(&buffer) orelse return error.NonblockingReceiveMissing;
        try std.testing.expectEqualSlices(u8, &([_]u8{1} ** 16), sample.payload);
    }
    if (mode != .disabled) try std.testing.expectEqual(@as(u64, 1), participant.appPolledDatagrams());
}
