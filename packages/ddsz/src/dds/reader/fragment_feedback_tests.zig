//! Packet-level fragment feedback serials, receive windows and reader targets.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const FragmentAssembly = @import("../fragment.zig").FragmentAssembly;
const security = @import("../security_endpoint.zig");
const sedp = @import("../../discovery/sedp.zig");

pub const Mode = enum {
    nack_counts,
    ack_counts,
    missing_prefix,
    complete_sample,
    advertised_limit,
    advertised_complete,
    directed_reader,
    nack_wrap,
    bitmap_limit,
    no_positive_ack,
    negative_ack,
    disabled_reader,
    ordinary_partial,
    ordinary_prefix,
    protected_fragment,
    protected_ordinary,
    automatic_retry,
    completed_retry,
    advertised_retry,
    data_gap_retry,
    protected_retry,
    sedp_refresh,
};

const feedback_wire = @import("feedback_wire_tests.zig");
const address = feedback_wire.address;
const receive = feedback_wire.receive;
const stepUntil = feedback_wire.stepUntil;

pub fn verify(comptime Participant: type, comptime handle: anytype, comptime mode: Mode) !void {
    return verifyImpl(Participant, handle, mode, null);
}

pub fn verifyRefresh(comptime Participant: type, comptime handle: anytype, comptime refresh: anytype) !void {
    return verifyImpl(Participant, handle, .sedp_refresh, refresh);
}

fn verifyImpl(comptime Participant: type, comptime handle: anytype, comptime mode: Mode, comptime refresh: anytype) !void {
    var advertised = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer advertised.close();
    var control = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer control.close();
    const dest = try address(advertised);
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 229,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
        .autoenable_created_entities = mode != .disabled_reader,
    });
    defer participant.deinit();
    const reader = try participant.createReader("ddsz/fragment-feedback", "Raw", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .disable_positive_acks = mode == .no_positive_ack or mode == .negative_ack,
        },
    });
    const protected = mode == .protected_fragment or mode == .protected_ordinary or mode == .protected_retry;
    var reader_key: ?security.KeyMaterial = null;
    if (protected) {
        var prng = std.Random.DefaultPrng.init(0x68);
        reader.security = security.ReaderState.init(prng.random(), 42, true);
        reader_key = reader.security.?.material;
    }
    var selected = reader.guid.entity;
    if (mode == .directed_reader) {
        selected = (try participant.createReader("ddsz/fragment-feedback", "Raw", .{
            .qos = .{ .reliability = .{ .kind = .reliable } },
        })).guid.entity;
    }
    const prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x68} ** 12 };
    const writer = types.Guid.init(prefix, types.EntityId.fromU32(0x103));
    try participant.remote_endpoints.put(std.testing.allocator, writer, .{
        .guid = writer,
        .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
        .kind = .writer,
        .topic_name = try std.testing.allocator.dupe(u8, "ddsz/fragment-feedback"),
        .type_name = try std.testing.allocator.dupe(u8, "Raw"),
        .reliability = .reliable,
        .durability = .volatile_,
        .history_depth = 1,
        .disable_positive_acks = mode == .no_positive_ack or mode == .negative_ack,
        .has_security_info = protected,
        .security_info = if (protected) .{
            .security_attributes = sedp.EndpointSecurityInfo.is_valid | sedp.EndpointSecurityInfo.submessage_protected,
            .plugin_security_attributes = sedp.EndpointSecurityInfo.plugin_is_valid | sedp.EndpointSecurityInfo.plugin_submessage_encrypted,
        } else .{},
        .unicast = types.Locator.udpV4(dest.ip, dest.port),
    });
    const partial = mode == .sedp_refresh or mode == .automatic_retry or mode == .completed_retry or mode == .advertised_retry or mode == .data_gap_retry or
        protected or mode == .ordinary_partial or mode == .ordinary_prefix or mode == .nack_counts or mode == .nack_wrap or mode == .bitmap_limit or
        mode == .advertised_limit or mode == .advertised_complete or mode == .directed_reader;
    const sn: i64 = if (mode == .completed_retry or mode == .protected_ordinary or mode == .ordinary_prefix or mode == .complete_sample or mode == .no_positive_ack) 1 else 7;
    const total: u32 = if (mode == .bitmap_limit) 300 else 4;
    if (partial) {
        var assembly: FragmentAssembly = .{
            .data = try std.testing.allocator.alloc(u8, total * 1024),
            .bitmap = try std.testing.allocator.alloc(u8, (total + 7) / 8),
            .sample_size = total * 1024,
            .fragment_size = 1024,
            .total_fragments = total,
            .received_count = 0,
            .last_seen_ns = types.monotonicNanos(),
        };
        @memset(assembly.bitmap, 0);
        _ = assembly.mark(0);
        assembly.received_count = 1;
        try participant.fragments.put(std.testing.allocator, .{ .writer = writer, .sn = sn }, assembly);
    }
    if (mode == .complete_sample or mode == .no_positive_ack) {
        const state = try participant.remote_endpoints.getPtr(writer).?.ensureRx(std.testing.allocator);
        _ = state.note(1);
    }
    if (mode == .nack_wrap) {
        const endpoint = participant.remote_endpoints.getPtr(writer).?;
        endpoint.nack_frag_count = std.math.maxInt(i32);
        (try endpoint.ensureRx(std.testing.allocator)).count = 30;
    }
    const last: u32 = if (mode == .advertised_limit or mode == .advertised_retry) 2 else if (mode == .advertised_complete) 1 else total;
    const heartbeat: wire.HeartbeatFragView = .{
        .reader_id = if (mode == .directed_reader) selected else .unknown,
        .writer_id = writer.entity,
        .sn = types.SequenceNumber.fromI64(sn),
        .last_fragment_num = last,
        .count = 1,
    };
    if (mode == .data_gap_retry) {
        const payload = [_]u8{0x43} ** 1024;
        handle(&participant, wire.DataFragView{
            .flags = 1,
            .key = false,
            .endian = .little,
            .reader_id = .unknown,
            .writer_id = writer.entity,
            .sn = types.SequenceNumber.fromI64(sn),
            .fragment_start = 3,
            .fragments_in_submessage = 1,
            .fragment_size = 1024,
            .sample_size = 4096,
            .inline_qos = null,
            .payload = &payload,
        }, try address(control), prefix);
        var buffer: [4096]u8 = undefined;
        try std.testing.expect(try advertised.recvFrom(&buffer, null) == null);
        const deadline = participant.fragments.get(.{ .writer = writer, .sn = sn }).?.feedback.due_ns;
        try std.testing.expect(deadline > types.monotonicNanos());
        try stepUntil(&participant, deadline);
        const feedback = try receive(advertised, reader_key);
        try std.testing.expect(feedback == .nack);
        try std.testing.expectEqual(@as(i32, 1), feedback.nack.count);
        try std.testing.expect(feedback.nack.fragment_set.contains(2));
        try std.testing.expect(!feedback.nack.fragment_set.contains(4));
        return;
    } else if (mode == .protected_ordinary or mode == .ordinary_partial or mode == .ordinary_prefix) {
        const ordinary: wire.HeartbeatView = .{
            .reader_id = .unknown,
            .writer_id = writer.entity,
            .first_sn = types.SequenceNumber.fromI64(1),
            .last_sn = types.SequenceNumber.fromI64(sn),
            .count = 1,
        };
        handle(&participant, ordinary, try address(control), prefix);
        const first = try receive(advertised, reader_key);
        const ack = try receive(advertised, reader_key);
        try std.testing.expect(first == .nack and ack == .ack);
        try std.testing.expectEqual(@as(i32, 1), first.nack.count);
        try std.testing.expectEqual(sn, first.nack.sn.toI64());
        try std.testing.expect(first.nack.fragment_set.contains(2));
        try std.testing.expect(!first.nack.fragment_set.contains(1));
        try std.testing.expectEqual(@as(i64, 1), ack.ack.sn_set.base.toI64());
        try std.testing.expectEqual(@as(u32, @intCast(sn - 1)), ack.ack.sn_set.num_bits);
        if (sn > 1) try std.testing.expect(ack.ack.sn_set.contains(types.SequenceNumber.fromI64(1)));
        var next = ordinary;
        next.count = 2;
        handle(&participant, next, try address(control), prefix);
        const second = try receive(advertised, reader_key);
        try std.testing.expect(second == .nack);
        try std.testing.expectEqual(@as(i32, 2), second.nack.count);
        return;
    } else {
        handle(&participant, heartbeat, try address(control), prefix);
    }
    if (mode == .advertised_complete or mode == .no_positive_ack or mode == .disabled_reader) {
        var buffer: [4096]u8 = undefined;
        try std.testing.expect(try advertised.recvFrom(&buffer, null) == null);
        return;
    }
    const first = try receive(advertised, reader_key);
    if (mode == .sedp_refresh) {
        try std.testing.expect(first == .nack);
        try std.testing.expectEqual(@as(i32, 1), first.nack.count);
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(std.testing.allocator);
        try sedp.writeEndpointData(std.testing.allocator, &payload, .{
            .guid = writer,
            .participant_guid = types.Guid.init(prefix, types.EntityId.participant),
            .kind = .writer,
            .topic_name = "ddsz/fragment-feedback",
            .type_name = "Raw",
            .qos = .{ .reliability = .{ .kind = .reliable } },
            .unicast_locator = types.Locator.udpV4(dest.ip, dest.port),
        });
        refresh(&participant, wire.DataView{
            .flags = wire.Flag.endian | wire.Flag.data,
            .endian = .little,
            .reader_id = types.EntityId.sedp_publications_reader,
            .writer_id = types.EntityId.sedp_publications_writer,
            .sn = types.SequenceNumber.fromI64(1),
            .inline_qos = null,
            .payload = payload.items,
        }, try address(control), prefix);
        try std.testing.expectEqual(@as(i32, 1), participant.remote_endpoints.getPtr(writer).?.nack_frag_count);
        try std.testing.expectEqual(@as(?i32, 1), participant.remote_endpoints.getPtr(writer).?.nack_frag_emitted);
        handle(&participant, heartbeat, try address(control), prefix);
        const second = try receive(advertised, reader_key);
        try std.testing.expect(second == .nack);
        try std.testing.expectEqual(@as(i32, 2), second.nack.count);
        return;
    } else if (mode == .automatic_retry or mode == .protected_retry or mode == .advertised_retry) {
        try std.testing.expect(first == .nack);
        try std.testing.expectEqual(@as(i32, 1), first.nack.count);
        for (2..5) |count| {
            const deadline = participant.fragments.get(.{ .writer = writer, .sn = sn }).?.feedback.due_ns;
            try std.testing.expect(deadline > 0);
            try stepUntil(&participant, deadline);
            const next = try receive(advertised, reader_key);
            try std.testing.expect(next == .nack);
            try std.testing.expectEqual(@as(i32, @intCast(count)), next.nack.count);
            if (mode == .advertised_retry) try std.testing.expect(!next.nack.fragment_set.contains(3) and !next.nack.fragment_set.contains(4));
        }
        try std.testing.expectEqual(@as(i64, 0), participant.fragments.get(.{ .writer = writer, .sn = sn }).?.feedback.due_ns);
        try stepUntil(&participant, types.monotonicNanos() + 100 * std.time.ns_per_ms);
        var buffer: [4096]u8 = undefined;
        try std.testing.expect(try advertised.recvFrom(&buffer, null) == null);
        return;
    } else if (mode == .completed_retry) {
        try std.testing.expect(first == .nack);
        var removed = participant.fragments.fetchRemove(.{ .writer = writer, .sn = sn }).?;
        removed.value.deinit(std.testing.allocator);
        _ = (try participant.remote_endpoints.getPtr(writer).?.ensureRx(std.testing.allocator)).note(sn);
        try stepUntil(&participant, types.monotonicNanos() + 80 * std.time.ns_per_ms);
        var buffer: [4096]u8 = undefined;
        try std.testing.expect(try advertised.recvFrom(&buffer, null) == null);
        return;
    }
    switch (mode) {
        .nack_counts, .protected_fragment => {
            try std.testing.expect(first == .nack);
            var next = heartbeat;
            next.count = 2;
            handle(&participant, next, try address(control), prefix);
            const second = try receive(advertised, reader_key);
            try std.testing.expectEqual(@as(i32, 1), first.nack.count);
            try std.testing.expectEqual(@as(i32, 2), second.nack.count);
        },
        .ack_counts => {
            try std.testing.expect(first == .ack);
            var next = heartbeat;
            next.count = 2;
            handle(&participant, next, try address(control), prefix);
            const second = try receive(advertised, reader_key);
            try std.testing.expectEqual(@as(i32, 1), first.ack.count);
            try std.testing.expectEqual(@as(i32, 2), second.ack.count);
        },
        .nack_wrap => {
            try std.testing.expect(first == .nack);
            try std.testing.expectEqual(std.math.minInt(i32), first.nack.count);
            try std.testing.expectEqual(@as(i32, 30), participant.remote_endpoints.getPtr(writer).?.rx.?.count);
        },
        .bitmap_limit => {
            try std.testing.expect(first == .nack);
            try std.testing.expectEqual(@as(u32, 2), first.nack.fragment_set.base);
            try std.testing.expectEqual(@as(u32, 256), first.nack.fragment_set.num_bits);
            try std.testing.expect(first.nack.fragment_set.contains(257));
            try std.testing.expect(!first.nack.fragment_set.contains(258));
        },
        .missing_prefix => {
            try std.testing.expect(first == .ack);
            try std.testing.expectEqual(@as(i64, 1), first.ack.sn_set.base.toI64());
            try std.testing.expect(first.ack.sn_set.contains(types.SequenceNumber.fromI64(1)));
            try std.testing.expect(first.ack.sn_set.contains(types.SequenceNumber.fromI64(7)));
        },
        .complete_sample => {
            try std.testing.expect(first == .ack);
            try std.testing.expectEqual(@as(i64, 2), first.ack.sn_set.base.toI64());
            try std.testing.expectEqual(@as(u32, 0), first.ack.sn_set.num_bits);
        },
        .advertised_limit => {
            try std.testing.expect(first == .nack);
            try std.testing.expect(first.nack.fragment_set.contains(2));
            try std.testing.expect(!first.nack.fragment_set.contains(3) and !first.nack.fragment_set.contains(4));
        },
        .directed_reader => {
            try std.testing.expect(first == .nack);
            try std.testing.expectEqual(selected, first.nack.reader_id);
        },
        .negative_ack => {
            try std.testing.expect(first == .ack);
            try std.testing.expect(first.ack.sn_set.contains(types.SequenceNumber.fromI64(1)));
            try std.testing.expect(first.ack.sn_set.num_bits > 0);
        },
        .advertised_complete, .no_positive_ack, .disabled_reader => unreachable,
        .ordinary_partial, .ordinary_prefix, .protected_ordinary => unreachable,
        .automatic_retry, .completed_retry, .advertised_retry, .data_gap_retry, .protected_retry => unreachable,
        .sedp_refresh => unreachable,
    }
    var buffer: [4096]u8 = undefined;
    try std.testing.expect(try control.recvFrom(&buffer, null) == null);
}
