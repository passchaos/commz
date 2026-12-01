//! Snapshot a requested history sample and emit plain or protected repairs.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const security = @import("../security.zig");

fn Snapshot(comptime Writer: type) type {
    return struct {
        writer: *Writer,
        payload: []u8,
        inline_qos: ?[]u8,
        timestamp: types.Timestamp,
        protected: bool,
        fragments: types.FragmentNumberSet,
    };
}

fn snapshot(participant: anytype, view: wire.NackFragView, src: transport.Address, prefix: types.GuidPrefix, remember: bool, comptime Ops: type) ?Snapshot(Ops.Writer) {
    const reader_guid = types.Guid.init(prefix, view.reader_id);
    const writer_guid = types.Guid.init(participant.guid_prefix, view.writer_id);
    participant.mutex.lock();
    var valid = false;
    defer {
        if (!valid) participant.repair_queue.cancel(writer_guid, reader_guid, view.sn);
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
    var matched = false;
    var protected = false;
    var delay_ns: i64 = 0;
    for (local.matched.items) |reader| {
        if (!reader.guid.eql(reader_guid)) continue;
        if (!reader.reliable or reader.acked_through >= view.sn.toI64()) return null;
        protected = reader.protected and local.security != null;
        delay_ns = reader.repair_timing.delay();
        matched = true;
        break;
    }
    if (!matched or participant.config.fragment_size == 0 or view.fragment_set.base == 0) return null;
    const sample = Ops.find_sample(local.historySlice(), view.sn.toI64()) orelse return null;
    const now = types.monotonicNanos();
    const lifespan_ns = local.qos.lifespan.toNanos();
    if (!local.qos.lifespan.isInfinite() and lifespan_ns > 0 and now - sample.timestamp_ns > lifespan_ns) return null;
    var size = sample.payload.len;
    if (protected) {
        if (local.security.?.payload_ctx) |ctx| size = security.payloadLen(size, ctx.kind);
    }
    const total: u32 = @intCast((size + participant.config.fragment_size - 1) / participant.config.fragment_size);
    var fragments: types.FragmentNumberSet = .{ .base = view.fragment_set.base };
    var bit: u32 = 0;
    while (bit < @min(view.fragment_set.num_bits, types.MAX_BITMAP_WORDS * 32)) : (bit += 1) {
        const fragment = @as(u64, view.fragment_set.base) + bit;
        if (fragment > total) break;
        if (view.fragment_set.contains(@intCast(fragment))) fragments.add(@intCast(fragment));
    }
    if (fragments.num_bits == 0) return null;
    if (remember) {
        const previous_due = participant.repair_queue.next_ns;
        _ = participant.repair_queue.remember(participant.gpa, .{
            .writer = writer_guid,
            .reader = reader_guid,
            .sn = view.sn,
            .fragments = fragments,
            .source = src,
            .full_sample_fragments = if (protected) total else 0,
            .sample_size = size,
            .payload_protected = protected and local.security.?.payload_ctx != null,
        }, now, delay_ns) catch false;
        if (participant.repair_queue.next_ns != 0 and
            (previous_due == 0 or participant.repair_queue.next_ns < previous_due)) participant.wake();
    }
    const encoded_payload = protected and local.security.?.payload_ctx != null;
    const payload: []u8 = if (encoded_payload) blk: {
        if (participant.repair_queue.cloneCipher(participant.gpa, writer_guid, reader_guid, view.sn) catch return null) |bytes| break :blk bytes;
        // Preserve this ciphertext across complementary loss and every
        // repair path. Re-encrypting each pass changes all fragments' IV.
        const encoded = Ops.protect_payload(participant, local, sample.payload, true) catch return null;
        const bytes = encoded.owned orelse return null;
        if (participant.repair_queue.putCipher(writer_guid, reader_guid, view.sn, bytes)) {
            break :blk participant.gpa.dupe(u8, bytes) catch return null;
        }
        if (participant.repair_queue.cloneCipher(participant.gpa, writer_guid, reader_guid, view.sn) catch null) |existing| {
            participant.gpa.free(bytes);
            break :blk existing;
        }
        participant.repair_queue.cancel(writer_guid, reader_guid, view.sn);
        break :blk bytes;
    } else participant.gpa.dupe(u8, sample.payload) catch return null;
    const inline_qos = if (sample.inline_qos) |bytes| participant.gpa.dupe(u8, bytes) catch {
        participant.gpa.free(payload);
        return null;
    } else null;
    valid = true;
    return .{ .writer = local, .payload = payload, .inline_qos = inline_qos, .timestamp = sample.timestamp, .protected = protected, .fragments = fragments };
}

pub fn handle(participant: anytype, view: wire.NackFragView, src: transport.Address, prefix: types.GuidPrefix, remember: bool, reverse: bool, comptime Ops: type) void {
    const sample = snapshot(participant, view, src, prefix, remember, Ops) orelse return;
    defer participant.gpa.free(sample.payload);
    defer if (sample.inline_qos) |bytes| participant.gpa.free(bytes);
    const dest = Ops.destination(participant, types.Guid.init(prefix, view.reader_id), src);
    if (participant.config.debug_packets) std.debug.print(
        "{s} NACK_FRAG sn={d} base={d} bits={d} count={d} source={f} repair={f}\n",
        .{ if (remember) "rx" else "retry", view.sn.toI64(), sample.fragments.base, sample.fragments.num_bits, view.count, src, dest },
    );
    const bytes = sample.payload;
    const fragment_size = participant.config.fragment_size;
    const total: u32 = @intCast((bytes.len + fragment_size - 1) / fragment_size);
    if (sample.protected) {
        // Retransmit one complete protected payload; selective ciphertext
        // fragments from different encryption IVs cannot be combined.
        var i: u32 = 0;
        while (i < total) : (i += 1) {
            const fragment = if (reverse) total - i else i + 1;
            const offset: usize = @as(usize, fragment - 1) * fragment_size;
            const len = @min(@as(usize, fragment_size), bytes.len - offset);
            Ops.send_fragment(participant, sample.writer, dest, prefix, view.reader_id, sample.writer.guid.entity, view.sn, fragment, fragment_size, @intCast(bytes.len), sample.inline_qos, bytes[offset .. offset + len], sample.timestamp, true, total) catch {};
        }
    } else {
        var bit: u32 = 0;
        while (bit < sample.fragments.num_bits) : (bit += 1) {
            const offset_bit = if (reverse) sample.fragments.num_bits - 1 - bit else bit;
            const fragment = sample.fragments.base + offset_bit;
            if (!sample.fragments.contains(fragment)) continue;
            const offset: usize = @as(usize, fragment - 1) * fragment_size;
            const len = @min(@as(usize, fragment_size), bytes.len - offset);
            Ops.send_fragment(participant, sample.writer, dest, prefix, view.reader_id, sample.writer.guid.entity, view.sn, fragment, fragment_size, @intCast(bytes.len), sample.inline_qos, bytes[offset .. offset + len], sample.timestamp, false, total) catch {};
        }
    }
}
