//! Whole-sample ACKNACK responses and bounded timer repair batches.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const security = @import("../security.zig");
const Sample = @import("../sample.zig").Sample;
const recovery = @import("recovery.zig");
const HeartbeatRange = @import("heartbeat.zig").Range;
const bitmap_limit = @import("../reliable.zig").ACK_BITMAP_BITS;
const suppression_ns = 2 * std.time.ns_per_ms;

fn Result(comptime Writer: type) type {
    return struct { writer: *Writer, count: usize = 0, protected: bool };
}

fn payloadSize(writer: anytype, size: usize, protect: bool) usize {
    if (protect) {
        if (writer.security) |state| {
            if (state.payload_ctx) |ctx| return security.payloadLen(size, ctx.kind);
        }
    }
    return size;
}

fn copySample(participant: anytype, sample: Sample) ?Sample {
    // Acknowledged samples release their payload; they can no longer be
    // repaired and must not be sent as empty data.
    if (sample.payload_released) return null;
    const payload = participant.gpa.dupe(u8, sample.payload) catch return null;
    const inline_qos = if (sample.inline_qos) |bytes| participant.gpa.dupe(u8, bytes) catch {
        participant.gpa.free(payload);
        return null;
    } else null;
    return .{ .sn = sample.sn, .payload = payload, .inline_qos = inline_qos, .key = sample.key, .timestamp_ns = sample.timestamp_ns, .timestamp = sample.timestamp };
}

fn release(participant: anytype, samples: []const Sample) void {
    for (samples) |sample| {
        participant.gpa.free(sample.payload);
        if (sample.inline_qos) |bytes| participant.gpa.free(bytes);
    }
}

fn collectAck(participant: anytype, view: wire.AckNackView, src: transport.Address, prefix: types.GuidPrefix, samples: []Sample, comptime Ops: type) ?Result(Ops.Writer) {
    const reader_guid = types.Guid.init(prefix, view.reader_id);
    const writer_guid = types.Guid.init(participant.guid_prefix, view.writer_id);
    participant.mutex.lock();
    defer {
        Ops.publish(participant);
        participant.mutex.unlock();
    }
    var writer: ?*Ops.Writer = null;
    for (participant.writers.items) |candidate| {
        if (candidate.guid.eql(writer_guid)) {
            writer = candidate;
            break;
        }
    }
    const local = writer orelse return null;
    var matched_index: ?usize = null;
    for (local.matched.items, 0..) |reader, index| {
        if (reader.guid.eql(reader_guid) and reader.reliable) {
            matched_index = index;
            break;
        }
    }
    const reader = &local.matched.items[matched_index orelse return null];
    const now = types.monotonicNanos();
    const through = view.sn_set.base.toI64() - 1;
    reader.acked_through = @max(reader.acked_through, through);
    // Recycle the payloads of samples every reader has acknowledged; only
    // this writer's volatile history can release them.
    Ops.acknowledged(participant, local);
    if (participant.repair_queue.items.items.len > 0) {
        if (participant.repair_queue.acknowledge(writer_guid, reader_guid, through, now)) |elapsed| reader.repair_timing.observe(elapsed);
        participant.repair_queue.discardUnrequestedSamples(writer_guid, reader_guid, &view.sn_set);
    }
    if (reader.initial_heartbeat_sn > 0 and through >= reader.initial_heartbeat_sn) reader.initial_heartbeat_sn = 0;
    const incoming = local.wait_incoming.load(.acquire);
    if (local.ack_waiters > 0 or (incoming > 0 and Ops.can_accept(local, incoming))) Ops.signal(local);
    var result: Result(Ops.Writer) = .{ .writer = local, .protected = reader.protected };
    if (view.sn_set.num_bits == 0) return result;
    const base = view.sn_set.base.toI64();
    if (base == reader.last_nack_base and now - reader.last_nack_ns < suppression_ns) return result;
    reader.last_nack_base = base;
    reader.last_nack_ns = now;
    const previous_due = participant.repair_queue.next_ns;
    const delay = reader.repair_timing.delay();
    const lifespan = local.qos.lifespan.toNanos();
    const payload_protected = reader.protected and local.security != null and local.security.?.payload_ctx != null;
    var bit: u32 = 0;
    while (bit < @min(view.sn_set.num_bits, types.MAX_BITMAP_WORDS * 32) and result.count < samples.len) : (bit += 1) {
        const requested = types.SequenceNumber.fromI64(base + bit);
        if (!view.sn_set.contains(requested) or requested.toI64() <= reader.acked_through) continue;
        const sample = Ops.find_sample(local.historySlice(), requested.toI64()) orelse continue;
        if (!local.qos.lifespan.isInfinite() and lifespan > 0 and now - sample.timestamp_ns > lifespan) continue;
        const copy = copySample(participant, sample) orelse break;
        samples[result.count] = copy;
        result.count += 1;
        const size = payloadSize(local, sample.payload.len, reader.protected);
        var fragments: types.FragmentNumberSet = .{ .base = 1 };
        fragments.add(1);
        const fragment_size = @max(@as(usize, 1), participant.config.fragment_size);
        _ = participant.repair_queue.remember(participant.gpa, .{
            .kind = .sample,
            .writer = writer_guid,
            .reader = reader_guid,
            .sn = requested,
            .source = src,
            .fragments = fragments,
            .sample_size = size,
            .full_sample_fragments = @intCast(@max(1, (size + fragment_size - 1) / fragment_size)),
            .payload_protected = payload_protected,
        }, now, delay) catch false;
        if (payload_protected) {
            // Populate the same cache used by fragment repair before the
            // response can race a timer or another retransmission path.
            if (Ops.protect_payload(participant, local, requested, prefix, view.reader_id, copy.payload, true)) |encoded| {
                if (encoded.owned) |bytes| participant.gpa.free(bytes);
            } else |_| {}
            if (!participant.repair_queue.hasCipher(writer_guid, reader_guid, requested)) participant.repair_queue.cancel(writer_guid, reader_guid, requested);
        }
    }
    if (participant.repair_queue.next_ns != 0 and
        (previous_due == 0 or participant.repair_queue.next_ns < previous_due)) participant.wake();
    return result;
}

pub fn handleAck(participant: anytype, view: wire.AckNackView, src: transport.Address, prefix: types.GuidPrefix, comptime Ops: type) void {
    var samples: [bitmap_limit]Sample = undefined;
    const result = collectAck(participant, view, src, prefix, &samples, Ops) orelse return;
    defer release(participant, samples[0..result.count]);
    if (result.count == 0) return;
    const dest = Ops.destination(participant, types.Guid.init(prefix, view.reader_id), src);
    Ops.send_batch(participant, result.writer, dest, prefix, view.reader_id, samples[0..result.count], result.protected) catch {};
}

pub fn retry(participant: anytype, requests: []const recovery.Request, reverse: bool, comptime Ops: type) void {
    if (requests.len == 0) return;
    const first = requests[0];
    var samples: [recovery.max_requests]Sample = undefined;
    var count: usize = 0;
    var writer: ?*Ops.Writer = null;
    var protect = false;
    participant.mutex.lock();
    for (participant.writers.items) |candidate| {
        if (candidate.guid.eql(first.writer)) {
            writer = candidate;
            break;
        }
    }
    var matched = false;
    if (writer) |local| {
        for (local.matched.items) |reader| {
            if (!reader.guid.eql(first.reader) or !reader.reliable) continue;
            matched = true;
            protect = reader.protected;
            const lifespan = local.qos.lifespan.toNanos();
            const now = types.monotonicNanos();
            for (0..requests.len) |i| {
                const request = requests[if (reverse) requests.len - 1 - i else i];
                if (request.sn.toI64() <= reader.acked_through) continue;
                const sample = Ops.find_sample(local.historySlice(), request.sn.toI64()) orelse {
                    participant.repair_queue.cancel(first.writer, first.reader, request.sn);
                    continue;
                };
                if (!local.qos.lifespan.isInfinite() and lifespan > 0 and now - sample.timestamp_ns > lifespan) {
                    participant.repair_queue.cancel(first.writer, first.reader, request.sn);
                    continue;
                }
                if (request.payload_protected and !participant.repair_queue.hasCipher(first.writer, first.reader, request.sn)) {
                    participant.repair_queue.cancel(first.writer, first.reader, request.sn);
                    continue;
                }
                samples[count] = copySample(participant, sample) orelse break;
                count += 1;
            }
            break;
        }
    }
    if (!matched) participant.repair_queue.cancelReader(first.writer, first.reader);
    Ops.publish(participant);
    participant.mutex.unlock();
    defer release(participant, samples[0..count]);
    if (count == 0) return;
    const dest = Ops.destination(participant, first.reader, first.source);
    Ops.send_batch(participant, writer.?, dest, first.reader.prefix, first.reader.entity, samples[0..count], protect) catch {};
}

fn messageSize(writer: anytype, plain: usize, protect: bool) usize {
    if (protect) {
        if (writer.security) |state| {
            if (state.message_ctx) |ctx| return security.submessageLen(plain, ctx.kind, 1);
        }
    }
    return plain;
}

fn header(participant: anytype, writer: anytype, prefix: types.GuidPrefix) !wire.Builder {
    var builder = try wire.Builder.init(participant.gpa, &writer.tx_buf, participant.guid_prefix, .little);
    if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
    return builder;
}

fn send(participant: anytype, writer: anytype, dest: transport.Address, prefix: types.GuidPrefix, comptime Ops: type) !void {
    if (Ops.should_drop(participant)) return;
    try Ops.transmit(participant, Ops.user_socket(participant, dest).*, dest, prefix, writer.tx_buf.items, true);
}

fn flush(participant: anytype, writer: anytype, builder: *wire.Builder, range: HeartbeatRange, dest: transport.Address, prefix: types.GuidPrefix, reader: types.EntityId, protect: bool, comptime Ops: type) !void {
    const data_len = writer.tx_buf.items.len;
    try range.append(participant, builder, writer, prefix, reader, false, protect, Ops.append_heartbeat);
    if (writer.tx_buf.items.len > participant.config.max_datagram_bytes) {
        writer.tx_buf.items.len = data_len;
        try send(participant, writer, dest, prefix, Ops);
        builder.* = try header(participant, writer, prefix);
        try range.append(participant, builder, writer, prefix, reader, false, protect, Ops.append_heartbeat);
    }
    try send(participant, writer, dest, prefix, Ops);
}

pub fn emitBatch(participant: anytype, writer: anytype, dest: transport.Address, prefix: types.GuidPrefix, reader: types.EntityId, samples: []const Sample, protect: bool, comptime Ops: type) !void {
    participant.mutex.lock();
    const range = HeartbeatRange.fromWriter(writer, types.Guid.init(prefix, reader));
    participant.mutex.unlock();
    const initial = range.initial_sn > 0 and !(range.first.toI64() == range.initial_sn and range.last.toI64() == range.initial_sn - 1);
    const reserve = messageSize(writer, 32, protect) * @as(usize, if (initial) 2 else 1);
    writer.send_lock.lock();
    var locked = true;
    defer if (locked) writer.send_lock.unlock();
    var builder = try header(participant, writer, prefix);
    var in_message: usize = 0;
    var fallback = false;
    for (samples) |sample| {
        const encoded = try Ops.protect_payload(participant, writer, sample.sn, prefix, reader, sample.payload, protect);
        defer if (encoded.owned) |bytes| participant.gpa.free(bytes);
        const qos_len = if (sample.inline_qos) |bytes| bytes.len else 0;
        const needed = 12 + messageSize(writer, 24 + qos_len + std.mem.alignForward(usize, encoded.bytes.len, 4), protect);
        if (in_message > 0 and writer.tx_buf.items.len + needed + reserve > participant.config.max_datagram_bytes) {
            try flush(participant, writer, &builder, range, dest, prefix, reader, protect, Ops);
            builder = try header(participant, writer, prefix);
            in_message = 0;
        }
        if (writer.tx_buf.items.len + needed > participant.config.max_datagram_bytes) {
            locked = false;
            writer.send_lock.unlock();
            const result = if (sample.key or sample.inline_qos != null)
                Ops.send_inline(participant, writer, dest, prefix, reader, writer.guid.entity, sample.sn, sample.inline_qos orelse &.{}, sample.payload, sample.key, sample.timestamp, protect)
            else
                Ops.send_data(participant, writer, dest, prefix, reader, writer.guid.entity, sample.sn, sample.inline_qos, sample.payload, sample.timestamp, protect, types.monotonicNanos(), true);
            writer.send_lock.lock();
            locked = true;
            try result;
            builder = try header(participant, writer, prefix);
            fallback = true;
            continue;
        }
        try builder.addInfoTimestamp(sample.timestamp);
        try Ops.append_data(participant, &builder, writer, prefix, reader, writer.guid.entity, sample.sn, sample.inline_qos, encoded.bytes, sample.key, protect);
        in_message += 1;
    }
    if (in_message > 0 or fallback) try flush(participant, writer, &builder, range, dest, prefix, reader, protect, Ops);
}
