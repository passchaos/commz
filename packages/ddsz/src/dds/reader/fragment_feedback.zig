//! HEARTBEAT_FRAG response selection and receive-window-safe feedback.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const qos = @import("../qos.zig");
const endpoint_security = @import("../security_endpoint.zig");
const counts = @import("../../rtps/count.zig");
const FragmentAssembly = @import("../fragment.zig").FragmentAssembly;

fn missingFragments(assembly: FragmentAssembly, advertised: u32) ?types.FragmentNumberSet {
    const available = @min(assembly.total_fragments, advertised);
    var first: u32 = @min(available, assembly.first_missing_fragment);
    while (first < available and assembly.isReceived(first)) first += 1;
    if (first == available) return null;
    var set: types.FragmentNumberSet = .{ .base = first + 1 };
    const limit = @min(available, first + 256);
    var fragment = first;
    while (fragment < limit) : (fragment += 1) {
        if (!assembly.isReceived(fragment)) set.add(fragment + 1);
    }
    return set;
}

pub const SampleFeedback = struct {
    ack: types.SequenceNumberSet,
    repair: ?struct { sn: types.SequenceNumber, fragments: types.FragmentNumberSet, count: i32 } = null,
};

/// Stop whole-sample requests at the first partial assembly and request its
/// missing fragments instead. The unchanged ACK base still acknowledges only
/// completed earlier samples. One bounded fragment request per ACK matches
/// CycloneDDS's bitmap construction and prevents repeated sample requests
/// from continually restarting a fragmented writer repair at fragment one.
pub fn splitSampleNack(participant: anytype, writer: types.Guid, reader: types.EntityId, set: *const types.SequenceNumberSet, dest: transport.Address) SampleFeedback {
    var result: SampleFeedback = .{ .ack = set.* };
    if (writer.entity.isBuiltin()) return result;
    participant.mutex.lock();
    defer participant.mutex.unlock();
    const endpoint = participant.remote_endpoints.getPtr(writer) orelse return result;
    if (endpoint.kind != .writer or endpoint.reliability != .reliable) return result;
    var bit: u32 = 0;
    while (bit < @min(set.num_bits, 256)) : (bit += 1) {
        const value = std.math.add(i64, set.base.toI64(), bit) catch return result;
        const sn = types.SequenceNumber.fromI64(value);
        if (!set.contains(sn)) continue;
        const assembly = participant.fragments.getPtr(.{ .writer = writer, .sn = value }) orelse continue;
        result.ack = types.SequenceNumberSet.init(set.base);
        var earlier: u32 = 0;
        while (earlier < bit) : (earlier += 1) {
            const prior = types.SequenceNumber.fromI64(set.base.toI64() + earlier);
            if (set.contains(prior)) result.ack.add(prior);
        }
        result.ack.num_bits = bit;
        result.ack.word_count = (bit + 31) / 32;
        if (missingFragments(assembly.*, assembly.total_fragments)) |fragments| {
            result.repair = .{ .sn = sn, .fragments = fragments, .count = counts.advance(&endpoint.nack_frag_count) };
            const previous = assembly.feedback.due_ns;
            assembly.feedback.sent(assembly.total_fragments, assembly.received_count, reader, types.monotonicNanos());
            participant.application_poll.deadlineChanged(previous, assembly.feedback.due_ns);
            assembly.feedback.source = dest;
        }
        noteWholeFeedback(participant, endpoint, &result.ack);
        return result;
    }
    noteWholeFeedback(participant, endpoint, &result.ack);
    return result;
}

fn noteWholeFeedback(participant: anytype, endpoint: anytype, set: *const types.SequenceNumberSet) void {
    const words = @min(set.word_count, set.words.len);
    for (set.words[0..words]) |word| {
        if (word != 0) {
            const previous = endpoint.whole_feedback.due_ns;
            endpoint.whole_feedback.request(set.base.toI64(), types.monotonicNanos());
            participant.application_poll.deadlineChanged(previous, endpoint.whole_feedback.due_ns);
            return;
        }
    }
    endpoint.whole_feedback.clear();
}

/// The caller holds the participant mutex while applying DATA_FRAG.
pub fn observe(participant: anytype, assembly: *FragmentAssembly, view: wire.DataFragView, source: transport.Address, now: i64) void {
    if (view.fragments_in_submessage == 0) return;
    const available = @min(assembly.total_fragments, @max(assembly.feedback.available, view.fragment_start + view.fragments_in_submessage - 1));
    if (missingFragments(assembly.*, available) != null) {
        const previous = assembly.feedback.due_ns;
        assembly.feedback.observe(available, assembly.received_count, view.reader_id, now);
        participant.application_poll.deadlineChanged(previous, assembly.feedback.due_ns);
        assembly.feedback.source = source;
    } else {
        assembly.feedback.due_ns = 0;
    }
}

/// At most sixteen independent assemblies are serviced per event-loop pass.
/// Removal on completion, expiry or unmatching automatically cancels retries.
pub fn retryDue(participant: anytype, now: i64, comptime Ops: type) void {
    var due: [16]struct { writer: types.Guid, sn: i64, available: u32, reader: types.EntityId, source: transport.Address } = undefined;
    var count: usize = 0;
    participant.mutex.lock();
    var it = participant.fragments.iterator();
    while (it.next()) |entry| {
        const feedback = &entry.value_ptr.feedback;
        if (feedback.due_ns == 0 or feedback.due_ns > now) continue;
        if (count == due.len) break;
        feedback.due_ns = 0;
        due[count] = .{ .writer = entry.key_ptr.writer, .sn = entry.key_ptr.sn, .available = feedback.available, .reader = feedback.reader_id, .source = feedback.source };
        count += 1;
    }
    participant.mutex.unlock();
    for (due[0..count]) |request| {
        handle(participant, .{
            .reader_id = request.reader,
            .writer_id = request.writer.entity,
            .sn = types.SequenceNumber.fromI64(request.sn),
            .last_fragment_num = request.available,
            .count = 0,
        }, request.source, request.writer.prefix, Ops);
    }
}

pub fn handle(participant: anytype, view: wire.HeartbeatFragView, src: transport.Address, prefix: types.GuidPrefix, comptime Ops: type) void {
    if (view.sn.toI64() <= 0 or view.last_fragment_num == 0) return;
    const writer_guid = types.Guid.init(prefix, view.writer_id);
    var reader_id: ?types.EntityId = null;
    var reader_key: ?endpoint_security.KeyMaterial = null;
    var nack: types.FragmentNumberSet = .{ .base = 1 };
    var ack: types.SequenceNumberSet = undefined;
    var nack_count: i32 = 0;
    var ack_count: i32 = 0;
    var reply_nack = false;
    var reply_ack = false;

    participant.mutex.lock();
    const endpoint = participant.remote_endpoints.getPtr(writer_guid) orelse {
        participant.mutex.unlock();
        return;
    };
    if (endpoint.kind != .writer or endpoint.reliability != .reliable) {
        participant.mutex.unlock();
        return;
    }
    const writer_qos: qos.WriterQos = .{
        .reliability = .{ .kind = endpoint.reliability },
        .durability = .{ .kind = endpoint.durability },
        .partition = endpoint.partition,
        .deadline = endpoint.deadline,
        .latency_budget = endpoint.latency_budget,
        .liveliness = endpoint.liveliness,
        .ownership = endpoint.ownership,
        .destination_order = endpoint.destination_order,
        .presentation = endpoint.presentation,
        .disable_positive_acks = endpoint.disable_positive_acks,
    };
    var positive_ack = false;
    for (participant.readers.items) |reader| {
        if (!reader.isEnabled() or !reader.qos.isReliable()) continue;
        if (!view.reader_id.eql(.unknown) and !view.reader_id.eql(reader.guid.entity)) continue;
        if (!std.mem.eql(u8, reader.topic_name, endpoint.topic_name) or !std.mem.eql(u8, reader.type_name, endpoint.type_name)) continue;
        if (!qos.writersMatch(writer_qos, reader.qos)) continue;
        reader_id = reader.guid.entity;
        positive_ack = !reader.qos.disable_positive_acks;
        if (endpoint.has_security_info and endpoint.security_info.hasProtection()) {
            if (reader.security) |state| reader_key = state.material;
        }
        break;
    }
    if (reader_id == null) {
        participant.mutex.unlock();
        return;
    }
    // Advertising one sample cannot acknowledge any earlier missing sample.
    const rx = endpoint.ensureRx(participant.gpa) catch {
        participant.mutex.unlock();
        return;
    };
    rx.highest = @max(rx.highest, view.sn.toI64());
    if (participant.fragments.getPtr(.{ .writer = writer_guid, .sn = view.sn.toI64() })) |assembly| {
        if (missingFragments(assembly.*, view.last_fragment_num)) |fragments| {
            nack = fragments;
            nack_count = counts.advance(&endpoint.nack_frag_count);
            reply_nack = true;
            const previous = assembly.feedback.due_ns;
            assembly.feedback.sent(@min(assembly.total_fragments, view.last_fragment_num), assembly.received_count, reader_id.?, types.monotonicNanos());
            participant.application_poll.deadlineChanged(previous, assembly.feedback.due_ns);
            assembly.feedback.source = src;
        }
        // If only later, unadvertised fragments are missing, wait for the
        // writer's next advertisement instead of requesting unsent data.
    } else {
        ack = rx.missingSet();
        reply_ack = ack.num_bits > 0 or positive_ack;
        if (reply_ack) ack_count = rx.nextCount();
    }
    participant.mutex.unlock();

    const dest = Ops.destination(participant, writer_guid, src);
    if (reply_nack) {
        Ops.nack(participant, dest, prefix, reader_id.?, view.writer_id, view.sn, &nack, nack_count, reader_key) catch {};
    } else if (reply_ack) {
        Ops.ack(participant, Ops.socket(participant, dest).*, dest, prefix, reader_id.?, view.writer_id, &ack, ack_count, ack.num_bits == 0, reader_key, true) catch {};
    }
}
