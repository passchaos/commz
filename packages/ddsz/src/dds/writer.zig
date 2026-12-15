//! Local DataWriter state and the public writer operations.

const std = @import("std");
const types = @import("../rtps/types.zig");
const qos = @import("qos.zig");
const security_endpoint = @import("security_endpoint.zig");
const status = @import("status.zig");
const waitset = @import("waitset.zig");
const sample_mod = @import("sample.zig");
const history_arena = @import("history_arena.zig");
const content_filter = @import("content_filter.zig");
const data_tags = @import("data_tags.zig");
const persistence_mod = @import("persistence.zig");
const participant_mod = @import("participant.zig");
const SpinLock = @import("../sync.zig").SpinLock;
const endpoint_record_mod = @import("endpoint_record.zig");

const MatchedReader = endpoint_record_mod.MatchedReader;

/// Idle gap above which `write` bypasses the coalescing queue.
/// Request/response traffic is slower than this and keeps the direct path;
/// streaming writes below it are batched.
const SYNC_GAP_NS: i64 = 10 * std.time.ns_per_us;

/// Coalescing staging limit. Reaching it makes the application thread flush
/// synchronously, bounding burst size and memory when the event thread lags.
const MAX_STAGING_BYTES: usize = 64 * 1024;
const OriginKey = endpoint_record_mod.OriginKey;

const Sample = sample_mod.Sample;
const Participant = participant_mod.Participant;
const LocalReader = participant_mod.LocalReader;

pub const LocalWriter = struct {
    participant: *Participant,
    guid: types.Guid,
    topic_name: []u8,
    type_name: []u8,
    partition: []u8,
    qos: qos.WriterQos,
    /// Owned backing for `qos.data_tags`.
    owned_data_tags: data_tags.Owned = .{},
    /// Maximum serialized sample size advertised in SEDP, 0 when unknown.
    type_max_size: u32 = 0,
    with_key: bool,
    /// Cached local-bus entry (opaque; the bus validates the type name).
    bus_entry: ?*anyopaque = null,
    loopback_endpoint: ?*endpoint_record_mod.EndpointRecord = null,
    ipc_announcement_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// False until `enable()` when EntityFactory.autoenable is disabled.
    enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// Topic entity this writer was created on, if any.
    topic_ref: ?*participant_mod.Topic = null,
    /// Publisher entity this writer belongs to, if any.
    publisher_ref: ?*participant_mod.Publisher = null,
    /// Owned copy of the serialized TypeInformation advertised in SEDP.
    type_information: []u8 = &.{},
    type_hash: ?[14]u8 = null,
    /// SCC length/index when the type is in a recursive component.
    type_scc_length: i32 = 0,
    type_scc_index: i32 = 0,
    next_sn: i64 = 1,
    /// Open coherent set: zero when none, otherwise the sequence number of the
    /// set's first sample. Guarded by the participant mutex.
    coherent_first_sn: i64 = 0,
    /// Nesting depth of `beginCoherentSet` calls.
    coherent_depth: u32 = 0,
    /// A transient/persistent writer retained after the application deleted
    /// it, so late joiners can replay its history.
    retired: bool = false,
    /// Monotonic time when the writer was retired (or when its last matched
    /// reader left), used by DurabilityService.cleanup_delay.
    retired_at_ns: i64 = 0,
    send_lock: SpinLock = .{},
    /// Serialize payload IV generation across application writes and repairs.
    payload_protection_lock: SpinLock = .{},
    tx_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Scratch buffer for an ACKNACK appended after a scatter/gather
    /// DATA_FRAG, whose payload is sent without a copy.
    piggyback_buf: std.ArrayListUnmanaged(u8) = .empty,
    pending_lock: SpinLock = .{},
    /// Coalescing staging buffer: [u32 little-endian length][payload] records.
    staging: std.ArrayListUnmanaged(u8) = .empty,
    /// Spare buffer retaining capacity across flushes.
    staging_spare: std.ArrayListUnmanaged(u8) = .empty,
    /// History payload storage. Reliable and durable writers copy every sample
    /// into history, and allocating each copy separately costs an mmap at
    /// large sizes (about 24 us for 64 KiB on the reference host). Payloads
    /// are bump-allocated inside chunks instead, and a chunk is recycled once
    /// all of its samples leave history.
    history_arena: history_arena.Arena = .{},
    staging_timestamp: types.Timestamp = .{},
    pending_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Serializes coalesced flushes with synchronous writes so sequence
    /// numbers always follow write order.
    flush_lock: SpinLock = .{},
    /// Monotonic time of the last send for this writer; used to pick the
    /// synchronous path for low-rate (latency-sensitive) writers.
    last_flush_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    source_timestamp_override: ?types.Timestamp = null,
    last_write_ns: i64 = 0,
    last_deadline_event_ns: i64 = 0,
    deadline_missed: u64 = 0,
    /// Instance handle reported by the most recent deadline miss.
    last_deadline_handle: [16]u8 = [_]u8{0} ** 16,
    /// Per-instance last write / last deadline event (keyed writers).
    instance_last_write_ns: std.AutoHashMapUnmanaged([16]u8, i64) = .empty,
    instance_deadline_event_ns: std.AutoHashMapUnmanaged([16]u8, i64) = .empty,
    history: std.ArrayListUnmanaged(Sample) = .empty,
    /// Index of the oldest live history entry. Entries before it have already
    /// been freed and are compacted away periodically.
    history_head: usize = 0,
    /// Index of the first history entry whose payload may still be live.
    /// Acknowledged volatile samples keep their entry but release their
    /// payload, and this cursor makes that scan incremental.
    release_cursor: usize = 0,
    /// Payload bytes in history that no matched reliable reader has
    /// acknowledged yet. Paced against `inflight_window_bytes`.
    inflight_bytes: usize = 0,
    /// Maximum unacknowledged payload bytes before a reliable write blocks.
    /// Zero disables the byte window and keeps the sample-count limit only.
    inflight_window_bytes: usize = 0,
    /// High-water mark of retained history samples.
    history_peak: u64 = 0,
    /// Disk log for reliable TRANSIENT/PERSISTENT writers; null when disk
    /// persistence is disabled.
    persistence: ?*persistence_mod.Log = null,
    /// History is being restored from the log; do not append replayed records
    /// back into it.
    replaying: bool = false,
    matched: std.ArrayListUnmanaged(MatchedReader) = .empty,
    last_heartbeat_ns: i64 = 0,
    /// Lowest acknowledged sequence at the last heartbeat. The write path
    /// only sends a heartbeat when this has not advanced, so steady ACK
    /// progress does not add control packets to the latency path.
    last_heartbeat_acked: i64 = -1,
    /// Transmission serials, protected by send_lock; unrelated to next_sn.
    heartbeat_count: i32 = 0,
    heartbeat_frag_count: i32 = 0,
    /// Wakeup for StatusCondition waiters (publication matched, deadline).
    status_fd: i32 = -1,
    status_waiters: usize = 0,
    status_pending: u32 = 0,
    /// Statuses changed since the last read, regardless of the mask.
    status_changed: u32 = 0,
    /// Statuses allowed to trigger the listener/StatusCondition.
    status_mask: u32 = status.all_mask,
    listener: ?WriterListener = null,
    /// Typed-writer hook for remote reader content filters.
    content_filter_context: ?*anyopaque = null,
    content_filter_callback: ?*const fn (context: ?*anyopaque, reader: types.Guid, filter: ?content_filter.Property) void = null,
    /// DDS-Security key material and protection contexts, created on the
    /// first protected match.
    security: ?security_endpoint.WriterState = null,
    /// Scratch buffer for a standalone DATA submessage before protection.
    security_sub_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Per-reader receiver-specific material for origin-authenticated
    /// metadata protection, keyed by remote reader GUID.
    origin_keys: std.AutoHashMapUnmanaged(types.Guid, OriginKey) = .empty,
    origin_mutex: SpinLock = .{},
    /// Wakeup for writers blocked on reliable history space.
    space_fd: i32 = -1,
    wait_incoming: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Number of threads waiting for acknowledgments of the current history.
    ack_waiters: usize = 0,
    matched_total: u64 = 0,
    matched_total_last_read: u64 = 0,
    matched_current_last_read: i64 = 0,
    /// Matched readers whose locator is not on this host. The local-bus
    /// publish path skips the matched-reader snapshot and the UDP fan-out
    /// entirely while this is zero. Guarded by the participant mutex.
    remote_matched: u32 = 0,
    /// Current shared-memory segment identity, updated by the bus on
    /// registration and generation replacement. The fused local publish
    /// compares the reader's announced capability against these without the
    /// bus lock.
    ipc_segment_id: u32 = 0,
    ipc_segment_generation: u64 = 0,
    /// Instance handle of the endpoint that matched or unmatched last.
    matched_last_handle: [16]u8 = [_]u8{0} ** 16,
    deadline_missed_last_read: u64 = 0,
    incompatible: std.ArrayListUnmanaged(types.Guid) = .empty,
    incompatible_count: u64 = 0,
    incompatible_last_read: u64 = 0,
    incompatible_policy: u32 = 0,
    last_liveliness_assert_ns: i64 = 0,
    last_liveliness_lost_ns: i64 = 0,
    liveliness_lost: u64 = 0,
    liveliness_lost_last_read: u64 = 0,

    pub fn deadlineMissedCount(self: *LocalWriter) u64 {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.deadline_missed;
    }

    /// Live history entries, oldest first.
    pub fn historySlice(self: *const LocalWriter) []const Sample {
        return self.history.items[self.history_head..];
    }

    /// Read and clear the writer's accumulated status changes.
    pub fn readStatus(self: *LocalWriter) status.WriterStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked();
        self.matched_total_last_read = self.matched_total;
        self.matched_current_last_read = @intCast(self.matched.items.len);
        self.deadline_missed_last_read = self.deadline_missed;
        self.incompatible_last_read = self.incompatible_count;
        self.liveliness_lost_last_read = self.liveliness_lost;
        self.status_pending = 0;
        self.status_changed = 0;
        return out;
    }

    fn clearStatusBitLocked(self: *LocalWriter, kind: status.StatusKind) void {
        const mask = status.bit(kind);
        self.status_pending &= ~mask;
        self.status_changed &= ~mask;
    }

    /// DDS `get_publication_matched_status`.
    pub fn getPublicationMatchedStatus(self: *LocalWriter) status.MatchedStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().publication_matched;
        self.matched_total_last_read = self.matched_total;
        self.matched_current_last_read = @intCast(self.matched.items.len);
        self.clearStatusBitLocked(.publication_matched);
        return out;
    }

    /// DDS `get_offered_deadline_missed_status`.
    pub fn getOfferedDeadlineMissedStatus(self: *LocalWriter) status.DeadlineMissedStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().offered_deadline_missed;
        self.deadline_missed_last_read = self.deadline_missed;
        self.clearStatusBitLocked(.offered_deadline_missed);
        return out;
    }

    /// DDS `get_offered_incompatible_qos_status`.
    pub fn getOfferedIncompatibleQosStatus(self: *LocalWriter) status.IncompatibleQosStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().offered_incompatible_qos;
        self.incompatible_last_read = self.incompatible_count;
        self.clearStatusBitLocked(.offered_incompatible_qos);
        return out;
    }

    /// DDS `get_liveliness_lost_status`.
    pub fn getLivelinessLostStatus(self: *LocalWriter) status.CountStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().liveliness_lost;
        self.liveliness_lost_last_read = self.liveliness_lost;
        self.clearStatusBitLocked(.liveliness_lost);
        return out;
    }

    /// DDS `get_datawriter_cache_status`.
    pub fn getDataWriterCacheStatus(self: *LocalWriter) status.DataWriterCacheStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return .{
            .sample_count = @intCast(self.history.items.len - self.history_head),
            .sample_count_peak = self.history_peak,
        };
    }

    /// DDS `get_status_changes`: changed status bits without clearing them.
    pub fn statusChanges(self: *LocalWriter) u32 {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.status_changed;
    }

    /// DDS `set_status_mask`: select which statuses trigger the listener and
    /// StatusCondition. Changed statuses remain visible through
    /// `statusChanges`/`readStatus`.
    pub fn setStatusMask(self: *LocalWriter, mask: u32) void {
        self.participant.mutex.lock();
        self.status_mask = mask;
        self.status_pending = self.status_changed & mask;
        const wake = self.status_pending != 0 and self.status_waiters > 0 and self.status_fd >= 0;
        self.participant.mutex.unlock();
        if (wake) {
            const one: u64 = 1;
            _ = std.os.linux.write(self.status_fd, std.mem.asBytes(&one), @sizeOf(u64));
        }
    }

    pub fn statusMask(self: *LocalWriter) u32 {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.status_mask;
    }

    /// Snapshot the writer status without clearing pending bits. The
    /// participant mutex must be held.
    pub fn buildStatusLocked(self: *LocalWriter) status.WriterStatus {
        const current: i64 = @intCast(self.matched.items.len);
        return .{
            .publication_matched = .{
                .total_count = self.matched_total,
                .total_count_change = self.matched_total - self.matched_total_last_read,
                .current_count = @intCast(current),
                .current_count_change = current - self.matched_current_last_read,
                .last_handle = self.matched_last_handle,
            },
            .offered_deadline_missed = .{
                .total_count = self.deadline_missed,
                .total_count_change = self.deadline_missed - self.deadline_missed_last_read,
                .last_instance_handle = self.last_deadline_handle,
            },
            .offered_incompatible_qos = .{
                .total_count = self.incompatible_count,
                .total_count_change = self.incompatible_count - self.incompatible_last_read,
                .last_policy_id = self.incompatible_policy,
            },
            .liveliness_lost = .{
                .total_count = self.liveliness_lost,
                .total_count_change = self.liveliness_lost - self.liveliness_lost_last_read,
            },
            .pending = self.status_pending,
        };
    }

    /// DDS `get_instance_handle`: the writer's 16-byte entity handle.
    pub fn instanceHandle(self: *LocalWriter) [16]u8 {
        return self.guid.toBytes();
    }

    /// DDS `get_statuscondition`: a StatusCondition bound to this writer.
    pub fn statusCondition(self: *LocalWriter) waitset.StatusCondition {
        return waitset.StatusCondition.initWriter(self);
    }

    /// Install the callback used to hand remote reader content filters to a
    /// typed writer. The callback runs with the participant mutex held.
    pub fn setContentFilterCallback(
        self: *LocalWriter,
        context: ?*anyopaque,
        callback: ?*const fn (context: ?*anyopaque, reader: types.Guid, filter: ?content_filter.Property) void,
    ) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.content_filter_context = context;
        self.content_filter_callback = callback;
    }

    /// Write a sample with a pre-encoded PID_CONTENT_FILTER_INFO parameter.
    pub fn writeWithFilterInfo(
        self: *LocalWriter,
        payload: []const u8,
        info: []const u8,
        params: sample_mod.WriteParams,
    ) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        return self.participant.writeUserSampleWithFilterInfo(self, payload, info, params);
    }

    /// Keyed write with an inline KeyHash and PID_CONTENT_FILTER_INFO.
    pub fn writeKeyedWithFilterInfo(
        self: *LocalWriter,
        payload: []const u8,
        key_hash: [16]u8,
        info: []const u8,
        params: sample_mod.WriteParams,
    ) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        return self.participant.writeUserWithFilterInfo(self, payload, key_hash, true, info, params);
    }

    /// Plain keyed write (no inline KeyHash) with PID_CONTENT_FILTER_INFO.
    pub fn writeTrackedWithFilterInfo(
        self: *LocalWriter,
        payload: []const u8,
        key_hash: [16]u8,
        info: []const u8,
        params: sample_mod.WriteParams,
    ) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        return self.participant.writeUserWithFilterInfo(self, payload, key_hash, false, info, params);
    }

    /// Return a copy of the current listener, if any.
    pub fn getListener(self: *LocalWriter) ?WriterListener {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.listener;
    }

    pub fn setListener(self: *LocalWriter, listener: WriterListener) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.listener = listener;
    }

    pub fn clearListener(self: *LocalWriter) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.listener = null;
    }

    /// DDS `enable`: announce the writer and join matching. A writer created
    /// with EntityFactory.autoenable disabled starts disabled.
    pub fn enable(self: *LocalWriter) !void {
        return self.participant.enableWriter(self);
    }

    pub fn isEnabled(self: *LocalWriter) bool {
        return self.enabled.load(.acquire);
    }

    pub fn getQos(self: *const LocalWriter) qos.WriterQos {
        return self.qos;
    }

    /// Domain participant that owns this writer.
    pub fn getParticipant(self: *const LocalWriter) *participant_mod.Participant {
        return self.participant;
    }

    /// Publisher entity this writer was created through, if any.
    pub fn getPublisher(self: *LocalWriter) ?*participant_mod.Publisher {
        return self.publisher_ref;
    }

    /// Topic entity this writer was created on, if any.
    pub fn getTopic(self: *LocalWriter) ?*participant_mod.Topic {
        return self.topic_ref;
    }

    pub fn matchedCount(self: *LocalWriter) usize {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.matched.items.len;
    }

    /// Copy the GUIDs of the remote readers matched to this writer.
    pub fn matchedSubscriptionGuids(self: *LocalWriter, gpa: std.mem.Allocator) ![]types.Guid {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = try gpa.alloc(types.Guid, self.matched.items.len);
        for (self.matched.items, 0..) |entry, i| out[i] = entry.guid;
        return out;
    }

    /// True when the remote reader GUID is in this writer's match set.
    pub fn hasMatchedReader(self: *LocalWriter, guid: types.Guid) bool {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        for (self.matched.items) |entry| {
            if (entry.guid.eql(guid)) return true;
        }
        return false;
    }

    fn publisherSuspended(self: *const LocalWriter) bool {
        const publisher = self.publisher_ref orelse return false;
        return publisher.suspend_depth.load(.acquire) != 0;
    }

    /// Reserve a zero-copy write loan. When the local bus is active the
    /// returned buffer lives inside a shared block; `publish` then sends it
    /// without copying the payload. Falls back to a heap buffer otherwise.
    pub fn loan(self: *LocalWriter, inline_qos: []const u8, max_payload: usize) !participant_mod.Participant.WriterLoan {
        return self.participant.loanWriter(self, inline_qos, max_payload);
    }

    pub fn requestIpcAnnouncement(self: *LocalWriter) void {
        self.ipc_announcement_pending.store(true, .release);
        self.participant.ipc_announcement_pending.store(true, .release);
    }

    /// Write one sample synchronously and return the RTPS identity used on
    /// the wire. DDS-RPC and ROS 2 service clients need it to correlate the
    /// reply's `related_sample_identity`. The adaptive coalescing queue
    /// assigns sequence numbers on the event thread, so this bypasses it.
    pub fn writeWithIdentity(self: *LocalWriter, payload: []const u8) !types.SampleIdentity {
        if (!self.isEnabled()) return error.NotEnabled;
        return self.participant.writeUserSampleWithIdentity(self, payload);
    }

    pub fn write(self: *LocalWriter, payload: []const u8) !void {
        return self.writeTracked(payload, null);
    }

    fn writeTracked(self: *LocalWriter, payload: []const u8, accepted: ?*usize) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        const suspended = self.publisherSuspended();
        // Staging needs the event thread to drain it; without one every
        // write must go out on the calling thread.
        const event_thread_ready = self.participant.running.load(.acquire) and
            self.participant.wake_fd >= 0;
        // FastDDS SYNCHRONOUS_PUBLISH_MODE hands the sample to the transport
        // before returning. A suspended publisher still defers until resume.
        if (!suspended and (self.qos.publish_mode == .synchronous or !event_thread_ready)) {
            return self.participant.writeUserSampleProgress(self, payload, accepted);
        }
        // Application-thread data polling runs the event loop in a sleeping
        // poll; staging would add a wake and a cross-thread flush to every
        // write, so send synchronously. Explicit ASYNCHRONOUS_PUBLISH_MODE
        // opts back into the queue.
        if (!suspended and self.qos.publish_mode == .adaptive and
            self.participant.config.app_thread_data_poll)
        {
            return self.participant.writeUserSampleProgress(self, payload, accepted);
        }
        // Adaptive batching: a writer that has been idle sends immediately
        // (ping-pong latency), while bursts are coalesced on the event thread
        // (throughput). The gap threshold sits between typical request/response
        // and streaming inter-write intervals. The queue-length check comes
        // first so a streaming writer never pays for a clock read.
        if (!suspended and self.qos.publish_mode == .adaptive and
            self.pending_count.load(.acquire) == 0)
        {
            const now = types.monotonicNanos();
            if (now - self.last_flush_ns.load(.acquire) > SYNC_GAP_NS) {
                self.flush_lock.lock();
                if (self.pending_count.load(.acquire) == 0) {
                    self.last_flush_ns.store(now, .release);
                    defer self.flush_lock.unlock();
                    return self.participant.writeUserSampleProgress(self, payload, accepted);
                }
                self.flush_lock.unlock();
            }
        }

        // Reliable writers throttle the application before enqueueing so the
        // event thread never has to discard unacknowledged samples.
        if (self.qos.isReliable()) {
            try self.participant.waitForHistorySpace(self, self.pending_count.load(.acquire) + 1, payload.len);
        }

        const gpa = self.participant.gpa;
        const record_len: u32 = @intCast(payload.len);
        var length_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &length_bytes, record_len, .little);
        self.pending_lock.lock();
        const was_empty = self.pending_count.load(.monotonic) == 0;
        if (was_empty) self.staging_timestamp = types.Timestamp.now();
        self.staging.ensureUnusedCapacity(gpa, 4 + payload.len) catch {
            self.pending_lock.unlock();
            return error.OutOfMemory;
        };
        self.staging.appendSliceAssumeCapacity(&length_bytes);
        self.staging.appendSliceAssumeCapacity(payload);
        _ = self.pending_count.fetchAdd(1, .monotonic);
        const over_limit = self.staging.items.len >= MAX_STAGING_BYTES;
        // Only the writer that starts a batch signals the event thread; the
        // rest ride along in the same flush. Flushing always happens on the
        // event thread so sequence numbers stay in write order.
        self.pending_lock.unlock();
        if (accepted) |progress| progress.* += 1;
        if (over_limit) {
            // Bound the burst size when the event thread cannot keep up.
            self.participant.flushWriter(self);
        } else if (was_empty) {
            self.participant.wake();
        }
    }

    pub fn writeBatch(self: *LocalWriter, payloads: []const []const u8) !void {
        var accepted: usize = 0;
        return self.writeBatchProgress(payloads, &accepted);
    }

    /// Report the prefix committed to the writer or staging queue even when
    /// the batch fails. Acceptance does not wait for reader acknowledgement.
    pub fn writeBatchProgress(self: *LocalWriter, payloads: []const []const u8, accepted: *usize) !void {
        accepted.* = 0;
        if (!self.isEnabled()) return error.NotEnabled;
        // A suspended publisher coalesces the whole batch and sends it on
        // resume, and ASYNCHRONOUS_PUBLISH_MODE queues each sample for the
        // event thread, so both go through the normal write path.
        if (self.publisherSuspended() or self.qos.publish_mode == .asynchronous) {
            for (payloads) |payload| try self.writeTracked(payload, accepted);
            return;
        }
        self.flushPending();
        return self.participant.writeUserBatchProgress(self, payloads, accepted);
    }

    /// Write one sample with explicit parameters: an RTPS source timestamp
    /// and/or the sample identity this sample replies to (DDS-RPC request/
    /// reply correlation). Bypasses the coalescing queue so the parameters
    /// apply to this sample only; pending coalesced samples are flushed first
    /// to preserve write order.
    /// DDS `write_w_timestamp`: write with an explicit RTPS source timestamp,
    /// restoring any previous override afterwards.
    pub fn writeAt(self: *LocalWriter, payload: []const u8, timestamp: types.Timestamp) !void {
        const previous = self.sourceTimestamp();
        self.setSourceTimestamp(timestamp);
        defer self.setSourceTimestamp(previous);
        try self.write(payload);
    }

    /// Keyed variant of `writeAt`.
    pub fn writeKeyedAt(
        self: *LocalWriter,
        payload: []const u8,
        key_hash: [16]u8,
        timestamp: types.Timestamp,
    ) !void {
        const previous = self.sourceTimestamp();
        self.setSourceTimestamp(timestamp);
        defer self.setSourceTimestamp(previous);
        try self.writeKeyed(payload, key_hash);
    }

    /// DDS `dispose_w_timestamp`.
    pub fn writeDisposeAt(
        self: *LocalWriter,
        key_payload: []const u8,
        key_hash: [16]u8,
        timestamp: types.Timestamp,
    ) !void {
        const previous = self.sourceTimestamp();
        self.setSourceTimestamp(timestamp);
        defer self.setSourceTimestamp(previous);
        try self.writeDispose(key_payload, key_hash);
    }

    /// DDS `unregister_instance_w_timestamp`.
    pub fn writeUnregisterAt(
        self: *LocalWriter,
        key_payload: []const u8,
        key_hash: [16]u8,
        timestamp: types.Timestamp,
    ) !void {
        const previous = self.sourceTimestamp();
        self.setSourceTimestamp(timestamp);
        defer self.setSourceTimestamp(previous);
        try self.writeUnregister(key_payload, key_hash);
    }

    pub fn writeWithParams(self: *LocalWriter, payload: []const u8, params: sample_mod.WriteParams) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        self.flushPending();
        return self.participant.writeUserSampleWithParams(self, payload, params);
    }

    /// Keyed variant of `writeWithParams`; the key hash feeds instance
    /// bookkeeping while the payload carries the key fields.
    pub fn writeKeyedWithParams(self: *LocalWriter, payload: []const u8, key_hash: [16]u8, params: sample_mod.WriteParams) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        self.flushPending();
        return self.participant.writeUserKeyedWithParams(self, payload, key_hash, params);
    }

    /// Open a coherent set (DDS 1.4 §2.2.2.6.1). Every sample written until
    /// the matching `endCoherentSet` is delivered to coherent-access readers
    /// as one unit. Requires `presentation.coherent_access` on the writer.
    /// Calls nest; the set closes when the outermost call ends.
    pub fn beginCoherentSet(self: *LocalWriter) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        return self.participant.beginCoherentSet(self);
    }

    /// Close the innermost coherent set. The outermost call emits the
    /// end-of-coherent-set marker that lets readers release the set.
    pub fn endCoherentSet(self: *LocalWriter) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        return self.participant.endCoherentSet(self);
    }

    /// Write a batch as one coherent set: begin, write, end.
    pub fn writeCoherentSet(self: *LocalWriter, payloads: []const []const u8) !void {
        try self.beginCoherentSet();
        self.writeBatch(payloads) catch |err| {
            self.endCoherentSet() catch {};
            return err;
        };
        try self.endCoherentSet();
    }

    /// Assert manual-by-topic liveliness to all matched readers.
    pub fn assertLiveliness(self: *LocalWriter) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        return self.participant.assertWriterLiveliness(self);
    }

    /// Update the writer QoS and re-announce the endpoint.
    pub fn setQos(self: *LocalWriter, new_qos: qos.WriterQos) !void {
        return self.participant.setWriterQos(self, new_qos);
    }

    /// Block until every matched reliable reader acknowledged all samples
    /// written so far, or the timeout expires. Returns true when acknowledged.
    pub fn waitForAcknowledgments(self: *LocalWriter, timeout_ms: i32) !bool {
        if (!self.isEnabled()) return error.NotEnabled;
        self.flushPending();
        return self.participant.waitForWriterAcks(self, timeout_ms);
    }

    pub fn setSourceTimestamp(self: *LocalWriter, timestamp: ?types.Timestamp) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.source_timestamp_override = timestamp;
    }

    pub fn sourceTimestamp(self: *LocalWriter) ?types.Timestamp {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.source_timestamp_override;
    }

    pub fn writeKeyed(self: *LocalWriter, payload: []const u8, key_hash: [16]u8) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        self.flushPending();
        return self.participant.writeUserKeyed(self, payload, key_hash);
    }

    /// Write a sample whose key is known to the caller without attaching an
    /// inline KeyHash. Used by keyed writers so DEADLINE can be tracked per
    /// instance while the wire payload stays unchanged.
    pub fn writeWithKeyHash(self: *LocalWriter, payload: []const u8, key_hash: [16]u8) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        self.flushPending();
        return self.participant.writeUserSampleTracked(self, payload, key_hash);
    }

    pub fn writeDispose(self: *LocalWriter, key_payload: []const u8, key_hash: [16]u8) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        self.flushPending();
        return self.participant.writeUserControl(self, key_payload, key_hash, 0x00000001);
    }

    pub fn writeUnregister(self: *LocalWriter, key_payload: []const u8, key_hash: [16]u8) !void {
        if (!self.isEnabled()) return error.NotEnabled;
        self.flushPending();
        return self.participant.writeUserControl(self, key_payload, key_hash, 0x00000002);
    }

    /// Send anything still queued by the automatic coalescer. Synchronous
    /// write APIs call this first so their samples keep write order.
    pub fn flushPending(self: *LocalWriter) void {
        if (self.participant.wake_fd < 0) return;
        self.flush_lock.lock();
        defer self.flush_lock.unlock();
        self.participant.flushWriterLocked(self);
    }

    pub fn topic(self: *const LocalWriter) []const u8 {
        return self.topic_name;
    }

    pub fn deinit(self: *LocalWriter, gpa: std.mem.Allocator) void {
        if (self.loopback_endpoint) |endpoint| {
            endpoint.deinit(gpa);
            gpa.destroy(endpoint);
            self.loopback_endpoint = null;
        }
        self.flush_lock.lock();
        if (self.persistence) |log| {
            log.close(self.historySlice());
            gpa.destroy(log);
            self.persistence = null;
        }
        self.staging.deinit(gpa);
        self.staging_spare.deinit(gpa);
        for (self.history.items[self.history_head..]) |sample| {
            // Chunk-backed payloads are released with their chunk below.
            if (sample.history_chunk == sample_mod.no_history_chunk) gpa.free(sample.payload);
            if (sample.inline_qos) |qos_bytes| gpa.free(qos_bytes);
        }
        self.history.deinit(gpa);
        self.history_arena.deinit(gpa);
        self.matched.deinit(gpa);
        self.incompatible.deinit(gpa);
        self.instance_last_write_ns.deinit(gpa);
        self.instance_deadline_event_ns.deinit(gpa);
        self.tx_buf.deinit(gpa);
        self.piggyback_buf.deinit(gpa);
        self.security_sub_buf.deinit(gpa);
        self.origin_keys.deinit(gpa);
        self.owned_data_tags.deinit(gpa);
        if (self.security) |*state| state.deinit();
        if (self.status_fd >= 0) _ = std.os.linux.close(self.status_fd);
        if (self.space_fd >= 0) _ = std.os.linux.close(self.space_fd);
        gpa.free(self.topic_name);
        gpa.free(self.type_name);
        if (self.partition.len != 0) gpa.free(self.partition);
        if (self.type_information.len != 0) gpa.free(self.type_information);
        // Unlock before destroying the storage; a deferred unlock would run
        // after the writer memory has been released.
        self.flush_lock.unlock();
        gpa.destroy(self);
    }
};

pub const ReaderListener = struct {
    context: ?*anyopaque = null,
    on_data_available: ?*const fn (context: ?*anyopaque, reader: *LocalReader) void = null,
    on_subscription_matched: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.MatchedStatus) void = null,
    on_liveliness_changed: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.LivelinessChangedStatus) void = null,
    on_requested_deadline_missed: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.DeadlineMissedStatus) void = null,
    on_sample_rejected: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.SampleRejectedStatus) void = null,
    on_sample_lost: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.CountStatus) void = null,
    on_requested_incompatible_qos: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.IncompatibleQosStatus) void = null,
};

pub const WriterListener = struct {
    context: ?*anyopaque = null,
    on_publication_matched: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.MatchedStatus) void = null,
    on_offered_deadline_missed: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.DeadlineMissedStatus) void = null,
    on_liveliness_lost: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.CountStatus) void = null,
    on_offered_incompatible_qos: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.IncompatibleQosStatus) void = null,
};

pub const StatusEvent = union(enum) {
    writer: struct { entity: *LocalWriter, mask: u32 },
    reader: struct { entity: *LocalReader, mask: u32 },
};
