//! Shared DDS acceptance for RTPS bytes and IPC-backed payloads.
const std = @import("std");
const ipc = @import("ipc");
const types = @import("../../rtps/types.zig");
const key_mod = @import("../key.zig");
const status = @import("../status.zig");
const content_filter = @import("../content_filter.zig");
const LocalReader = @import("../reader.zig").LocalReader;
const InstanceState = @import("../sample.zig").InstanceState;
pub const SharedPayload = @import("shared_payload.zig").SharedPayload;

pub const Input = struct {
    writer_guid: types.Guid,
    sn: types.SequenceNumber,
    payload: []const u8,
    status_info: u32,
    key_hash: ?[16]u8,
    has_key: bool,
    timestamp: types.Timestamp,
    rx_now: i64,
    related_identity: ?types.SampleIdentity,
    content_filter_info: ?content_filter.FilterInfoView,
    owned_payload: ?[]u8,
    shared: ?*SharedPayload = null,
};

/// The participant mutex is held. Returns whether heap ownership moved.
pub fn accept(participant: anytype, reader: *LocalReader, endpoint: anytype, input: Input, comptime ops: anytype) bool {
    const writer_guid = input.writer_guid;
    const sn = input.sn;
    const payload = input.payload;
    const status_info = input.status_info;
    const key_hash = input.key_hash;
    const has_key = input.has_key;
    const timestamp = input.timestamp;
    const rx_now = input.rx_now;
    const related_identity = input.related_identity;
    const content_filter_info = input.content_filter_info;
    const owned_payload = input.owned_payload;
    reader.maybePurgeExpiredLocked(rx_now);
    // The queue entry is large and the queue can exceed L2 during a
    // burst; start the write-allocate for the next slot early.
    if (reader.queue.items.len < reader.queue.capacity) {
        @prefetch(reader.queue.items.ptr + reader.queue.items.len, .{ .rw = .write, .locality = 3 });
    }
    const instance_state: InstanceState = if ((status_info & 0x1) != 0)
        .disposed
    else if ((status_info & 0x2) != 0)
        .unregistered
    else
        .alive;
    const is_control = (status_info & 0x3) != 0 or has_key;
    // Primitive widening: rewrite a writer-typed payload into the reader
    // layout before filters, key extraction and queueing see it.
    var coerced: ?[]u8 = null;
    defer if (coerced) |buf| participant.gpa.free(buf);
    var effective_payload = payload;
    if (!is_control) {
        if (ops.coerce(participant, reader, endpoint, payload) catch return false) |buf| {
            coerced = buf;
            effective_payload = buf;
        }
    }
    // Content filters run before instance/key bookkeeping so a filtered
    // sample is indistinguishable from one that never arrived. A writer
    // that evaluated the filter for us provides the result through
    // PID_CONTENT_FILTER_INFO; otherwise the local callback runs.
    if (!is_control and !ops.filter(reader, effective_payload, content_filter_info)) return false;
    // Keyed topics written without an inline KeyHash (plain write())
    // still carry the key fields in the payload; derive the instance
    // handle when the typed reader installed a key extractor.
    var derived_key_buf: std.ArrayList(u8) = .empty;
    defer derived_key_buf.deinit(participant.gpa);
    var effective_key = key_hash;
    if (effective_key == null and !is_control and reader.with_key) {
        if (reader.key_extractor) |extract| {
            if (extract(reader.key_context, effective_payload, &derived_key_buf, participant.gpa)) {
                effective_key = key_mod.hashBytes(derived_key_buf.items);
            }
        }
    }
    // Late packets whose source timestamp is older than the writer's
    // lifespan are not delivered.
    if (!is_control and !endpoint.lifespan.isInfinite()) {
        const lifespan_ns = endpoint.lifespan.toNanos();
        if (lifespan_ns > 0 and timestamp.seconds != 0 and
            types.Timestamp.now().elapsedNanosSince(timestamp) > lifespan_ns)
        {
            return false;
        }
    }
    var view_new = false;
    var generation: u32 = 0;
    var disposed_generations: u32 = 0;
    var no_writers_generations: u32 = 0;
    if (effective_key) |hash| {
        const previous = reader.instances.get(hash);
        view_new = previous == null or (instance_state == .alive and previous.? != .alive);
        if (previous == null and reader.key_extractor != null and
            !reader.instance_keys.contains(hash) and
            reader.instance_keys.count() < LocalReader.MAX_CACHED_INSTANCE_KEYS)
        {
            if (derived_key_buf.items.len > 0) {
                if (participant.gpa.dupe(u8, derived_key_buf.items)) |owned| {
                    reader.instance_keys.put(participant.gpa, hash, owned) catch participant.gpa.free(owned);
                } else |_| {}
            } else {
                var key_buf: std.ArrayList(u8) = .empty;
                defer key_buf.deinit(participant.gpa);
                const extract = reader.key_extractor.?;
                if (extract(reader.key_context, effective_payload, &key_buf, participant.gpa)) {
                    if (participant.gpa.dupe(u8, key_buf.items)) |owned| {
                        reader.instance_keys.put(participant.gpa, hash, owned) catch participant.gpa.free(owned);
                    } else |_| {}
                }
            }
        }
        if (previous == null) {
            reader.instance_generation.put(participant.gpa, hash, 0) catch {};
        } else if (view_new) {
            const next = (reader.instance_generation.get(hash) orelse 0) + 1;
            reader.instance_generation.put(participant.gpa, hash, next) catch {};
            generation = next;
        } else {
            generation = reader.instance_generation.get(hash) orelse 0;
        }
        if (previous == null or previous.? != instance_state) {
            reader.instance_state_since.put(participant.gpa, hash, rx_now) catch {};
            if (instance_state == .disposed) {
                const count = (reader.instance_disposed_generations.get(hash) orelse 0) + 1;
                reader.instance_disposed_generations.put(participant.gpa, hash, count) catch {};
            } else if (instance_state == .unregistered) {
                const count = (reader.instance_no_writers_generations.get(hash) orelse 0) + 1;
                reader.instance_no_writers_generations.put(participant.gpa, hash, count) catch {};
            }
        }
        disposed_generations = reader.instance_disposed_generations.get(hash) orelse 0;
        no_writers_generations = reader.instance_no_writers_generations.get(hash) orelse 0;
        reader.instances.put(participant.gpa, hash, instance_state) catch {};
        if (!is_control and reader.qos.ownership == .exclusive) {
            const strength = endpoint.ownership_strength;
            if (reader.instance_owner.get(hash)) |owner| {
                if (strength < owner.strength or
                    (strength == owner.strength and writer_guid.order(owner.writer) == .lt))
                {
                    return false;
                }
            }
            reader.instance_owner.put(participant.gpa, hash, .{
                .writer = writer_guid,
                .strength = strength,
            }) catch {};
        }
    }
    if (!is_control and reader.qos.destination_order == .source and timestamp.seconds != 0) {
        if (effective_key) |hash| {
            if (reader.instance_last_source.get(hash)) |last_source| {
                if (types.Timestamp.order(timestamp, last_source) == .lt) return false;
            }
            reader.instance_last_source.put(participant.gpa, hash, timestamp) catch {};
        } else {
            if (types.Timestamp.order(timestamp, reader.last_source_timestamp) == .lt) return false;
            reader.last_source_timestamp = timestamp;
        }
    }
    const filter_ns = reader.qos.time_based_filter.toNanos();
    if (!is_control and filter_ns > 0) {
        if (effective_key) |hash| {
            const last_delivery = reader.instance_last_delivery_ns.get(hash) orelse 0;
            if (rx_now - last_delivery < filter_ns) return false;
            reader.instance_last_delivery_ns.put(participant.gpa, hash, rx_now) catch {};
        } else {
            if (rx_now - reader.last_delivery_ns < filter_ns) return false;
            reader.last_delivery_ns = rx_now;
        }
    }
    if (!is_control) {
        if (effective_key) |hash| reader.instance_last_receive_ns.put(participant.gpa, hash, rx_now) catch {};
        for (reader.matched.items) |*matched| {
            if (matched.guid.eql(writer_guid)) matched.last_liveliness_ns = rx_now;
        }
        reader.last_receive_ns = rx_now;
    }
    const reject_reason = reader.rejectionReasonLocked(effective_key);
    if (reject_reason != .not_rejected) {
        reader.sample_rejected += 1;
        reader.sample_rejected_last_reason = reject_reason;
        reader.sample_rejected_last_handle = effective_key orelse [_]u8{0} ** 16;
        ops.notify(reader, .sample_rejected);
        return false;
    }
    var offset: usize = 0;
    var sample_len = effective_payload.len;
    var owned: ?[]u8 = null;
    var ipc_slot: ?*ipc.shm.topic.Received = null;
    if (coerced) |buf| {
        owned = buf;
        sample_len = buf.len;
    } else if (owned_payload) |buf| {
        owned = buf;
        sample_len = buf.len;
    } else if (input.shared) |shared| {
        const slot = reader.acquireIpcSampleLocked() orelse return false;
        slot.* = shared.sample.*;
        slot.released = false;
        var can_share = true;
        if (shared.moved) {
            if (shared.sample.topic.arena.single_ref) {
                can_share = false;
            } else {
                shared.sample.topic.arena.retain(shared.sample.handle) catch {
                    can_share = false;
                };
            }
        }
        if (can_share) {
            ipc_slot = slot;
            offset = shared.offset;
        } else {
            // A direct/single-reference block can only be handed to one
            // reader; additional matches retain DDS semantics by copying.
            slot.released = true;
            reader.releaseIpcSampleLocked(slot);
            offset = reader.arena.items.len;
            reader.arena.appendSlice(participant.gpa, effective_payload) catch return false;
        }
    } else {
        offset = reader.arena.items.len;
        reader.arena.appendSlice(participant.gpa, effective_payload) catch return false;
    }
    if (effective_key == null) {
        view_new = !reader.unkeyed_seen;
        reader.unkeyed_seen = true;
    }
    reader.queue.append(participant.gpa, .{
        .offset = offset,
        .len = sample_len,
        .sn = sn,
        .writer_guid = writer_guid,
        .valid = !is_control,
        .instance_state = instance_state,
        .key_hash = effective_key,
        .timestamp = timestamp,
        .view_new = view_new,
        .generation = generation,
        .disposed_generations = disposed_generations,
        .no_writers_generations = no_writers_generations,
        .related_identity = related_identity,
        .owned = owned,
        .ipc = ipc_slot,
    }) catch {
        if (ipc_slot) |slot| {
            if (!input.shared.?.moved) slot.released = true;
            reader.releaseIpcSampleLocked(slot);
        } else if (owned == null) {
            reader.arena.items.len = offset;
        }
        return false;
    };
    if (ipc_slot != null) input.shared.?.moved = true;
    if (coerced != null) coerced = null;
    reader.enqueued_total +%= 1;
    reader.noteQueued(effective_key);
    reader.publishQueueStateLocked();
    // Notify and wake only after the sample is actually queued. A waiter
    // that is busy-spinning on the queue hint notices the sample without
    // the eventfd write; only blocked waiters need the wakeup.
    if (reader.data_fd >= 0 and reader.waiters > 0 and
        reader.waiters > reader.spinning_waiters.load(.acquire)) reader.wake_pending = true;
    var has_data_listener = false;
    if (reader.listener) |listener| has_data_listener = listener.on_data_available != null;
    if (!has_data_listener) {
        if (reader.subscriber_ref) |subscriber| {
            if (subscriber.listener) |listener| {
                has_data_listener = listener.on_data_on_readers != null or
                    listener.on_data_available != null;
            }
        }
    }
    if (!has_data_listener) {
        if (participant.config.listener) |listener| {
            has_data_listener = listener.on_data_on_readers != null or
                listener.on_data_available != null;
        }
    }
    if (has_data_listener) reader.notify_pending = true;
    const max_samples: usize = @intCast(@max(reader.qos.resource_limits.max_samples, 1));
    if (reader.queue.items.len - reader.queue_head > max_samples) {
        const rejected = reader.queue.items.len - reader.queue_head - max_samples;
        var drop_i: usize = 0;
        while (drop_i < rejected) : (drop_i += 1) {
            reader.noteRemoved(reader.queue.items[reader.queue_head + drop_i].key_hash);
        }
        reader.discardQueuePrefixLocked(rejected);
        reader.sample_rejected += @intCast(rejected);
        reader.sample_rejected_last_reason = .rejected_by_samples_limit;
        ops.notify(reader, .sample_rejected);
    }
    if (reader.queue_head == reader.queue.items.len) {
        reader.clearQueueLocked();
    } else {
        reader.maybeCompactLocked();
    }
    return owned_payload != null and owned != null and owned.?.ptr == owned_payload.?.ptr;
}
