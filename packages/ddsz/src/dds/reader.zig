//! Local DataReader state and the public reader operations.

const std = @import("std");
const ipc = @import("ipc");
const types = @import("../rtps/types.zig");
const qos = @import("qos.zig");
const security_endpoint = @import("security_endpoint.zig");
const status = @import("status.zig");
const coherent = @import("coherent.zig");
const content_filter = @import("content_filter.zig");
const content_filtered_topic_mod = @import("content_filtered_topic.zig");
const data_tags = @import("data_tags.zig");
const ordered = @import("ordered.zig");
const sample_mod = @import("sample.zig");
const endpoint_record_mod = @import("endpoint_record.zig");
const participant_mod = @import("participant.zig");
const coercion = @import("xtypes/coercion.zig");
const waitset = @import("waitset.zig");
const ReaderListener = @import("writer.zig").ReaderListener;

const QueuedSample = sample_mod.QueuedSample;
const ReceivedSample = sample_mod.ReceivedSample;
const SampleInfo = sample_mod.SampleInfo;
const InstanceState = sample_mod.InstanceState;
const SampleState = sample_mod.SampleState;
const ViewState = sample_mod.ViewState;
const queuedSampleMatches = sample_mod.queuedSampleMatches;
const MatchedWriter = endpoint_record_mod.MatchedWriter;
const Participant = participant_mod.Participant;
const notifyReaderStatus = participant_mod.notifyReaderStatus;
const IpcHolder = @import("reader/shared_payload.zig").Holder;
const application_poll_mod = @import("reader/application_poll.zig");
const reactor_loop_mod = @import("reactor_loop.zig");

/// One sample handed to `enqueueLocalBatch` from the shared-memory fast path.
pub const LocalSample = struct {
    payload: []const u8,
    sn: types.SequenceNumber,
    writer_guid: types.Guid,
    timestamp: types.Timestamp,
    related_identity: ?types.SampleIdentity,
    inline_qos: []const u8 = &.{},
    has_key: bool = false,
};

pub const InstanceOwner = struct {
    writer: types.Guid,
    strength: i32,
};

pub const LocalReader = struct {
    /// Upper bound on cached instance keys used by DDS get_key_value.
    pub const MAX_CACHED_INSTANCE_KEYS = 4096;

    participant: *Participant,
    collection_profile: @import("../cdr/collection_profile.zig").CollectionProfile = .standard,

    guid: types.Guid,
    topic_name: []u8,
    type_name: []u8,
    partition: []u8,
    qos: qos.ReaderQos,
    /// Owned backing for `qos.data_tags`.
    owned_data_tags: data_tags.Owned = .{},
    /// Maximum serialized sample size advertised in SEDP, 0 when unknown.
    type_max_size: u32 = 0,
    with_key: bool,
    /// False until `enable()` when EntityFactory.autoenable is disabled.
    enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// Topic entity this reader was created on, if any.
    topic_ref: ?*participant_mod.Topic = null,
    /// ContentFilteredTopic this reader was created on, if any.
    cft_ref: ?*content_filtered_topic_mod.ContentFilteredTopic = null,
    /// Typed filter refresh hook, invoked after the CFT expression
    /// parameters change so the local evaluator can be recompiled.
    cft_refresh_fn: ?*const fn (context: ?*anyopaque) void = null,
    cft_refresh_context: ?*anyopaque = null,
    /// Subscriber entity this reader belongs to, if any.
    subscriber_ref: ?*participant_mod.Subscriber = null,
    /// Owned copy of the serialized TypeInformation advertised in SEDP.
    type_information: []u8 = &.{},
    type_hash: ?[14]u8 = null,
    /// SCC length/index when the type is in a recursive component.
    type_scc_length: i32 = 0,
    type_scc_index: i32 = 0,
    /// Parsed writer layouts for XTypes primitive widening. Only used on the
    /// receive path for peers that advertise the coercion capability.
    coercion_cache: coercion.Cache = .{},
    queue: std.ArrayListUnmanaged(QueuedSample) = .empty,
    /// Payload bytes for queued samples. Keeping payloads in one arena makes
    /// the receive path allocation-free in steady state.
    arena: std.ArrayListUnmanaged(u8) = .empty,
    /// Samples held back while their coherent set is incomplete. Only used
    /// when the reader's PRESENTATION QoS requests `coherent_access`.
    coherent: coherent.Hold = .{},
    /// Out-of-order samples held for PRESENTATION.ordered_access.
    ordered: ordered.Hold = .{},
    queue_head: usize = 0,
    enqueued_total: u64 = 0,
    ipc_announcement_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// High-water mark of queued samples, for `get_datareader_cache_status`.
    queue_peak: u64 = 0,
    /// Lock-free emptiness hint for the take fast path. Updated under the
    /// participant mutex whenever the queue is appended to or drained.
    queue_nonempty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Matched writers whose locator is not on this host. Zero means the
    /// reader can rely on the local bus and throttle UDP socket polls.
    remote_matched: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Matched reliable writers. A nonzero count keeps the local delivery on
    /// the queue path, where the reliable receive window and ACKs are
    /// maintained.
    reliable_matched: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Empty-poll countdown before the next UDP socket poll on a local-only
    /// reader (see `readyForTake`).
    udp_poll_ticks: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Cached local-bus entry/slot for this reader (opaque to avoid importing
    /// the bus module). The bus validates `slot.reader` before use, so a stale
    /// index falls back to the topic-name lookup.
    bus_slot_entry: ?*anyopaque = null,
    bus_slot_index: u32 = 0,
    /// Cached `canBypassLocalAcceptance` result for single-threaded readers.
    /// The participant epoch advances on match, QoS, filter and listener
    /// changes; the delivery cache dirty flag covers topology changes.
    bypass_epoch: u64 = 0,
    bypass_value: bool = false,
    /// Recycled one-sample loan storage. Bit i set means entry i is in use.
    loan_storage: [8]LoanStorage = undefined,
    loan_storage_used: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// A waiter is busy-spinning on `queue_nonempty`; the enqueue path can
    /// skip the eventfd wakeup because the spin notices the hint directly.
    /// Counted so a blocked waiter still gets its wakeup.
    spinning_waiters: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    matched: std.ArrayListUnmanaged(MatchedWriter) = .empty,
    instances: std.AutoHashMapUnmanaged([16]u8, InstanceState) = .empty,
    instance_generation: std.AutoHashMapUnmanaged([16]u8, u32) = .empty,
    /// Monotonic time when each instance entered its current state, used by
    /// READER_DATA_LIFECYCLE autopurge.
    instance_state_since: std.AutoHashMapUnmanaged([16]u8, i64) = .empty,
    /// DDS SampleInfo generation counters per instance.
    instance_disposed_generations: std.AutoHashMapUnmanaged([16]u8, u32) = .empty,
    instance_no_writers_generations: std.AutoHashMapUnmanaged([16]u8, u32) = .empty,
    last_purge_ns: i64 = 0,
    /// Queued sample counts per keyed instance, used for resource limits.
    instance_counts: std.AutoHashMapUnmanaged([16]u8, u32) = .empty,
    unkeyed_queued: u32 = 0,
    queued_instances: usize = 0,
    instance_owner: std.AutoHashMapUnmanaged([16]u8, InstanceOwner) = .empty,
    instance_last_delivery_ns: std.AutoHashMapUnmanaged([16]u8, i64) = .empty,
    instance_last_source: std.AutoHashMapUnmanaged([16]u8, types.Timestamp) = .empty,
    /// Optional type-aware key extractor installed by the typed API. It runs
    /// once per new keyed instance and caches the serialized key.
    key_extractor: ?*const fn (context: ?*anyopaque, payload: []const u8, out: *std.ArrayList(u8), gpa: std.mem.Allocator) bool = null,
    key_context: ?*anyopaque = null,
    /// Serialized keys per instance handle, used by DDS get_key_value.
    instance_keys: std.AutoHashMapUnmanaged([16]u8, []u8) = .empty,
    last_source_timestamp: types.Timestamp = .{},
    last_delivery_ns: i64 = 0,
    last_receive_ns: i64 = 0,
    last_deadline_event_ns: i64 = 0,
    deadline_missed: u64 = 0,
    /// Instance handle reported by the most recent deadline miss.
    last_deadline_handle: [16]u8 = [_]u8{0} ** 16,
    /// Per-instance last receive / last deadline event (keyed readers).
    instance_last_receive_ns: std.AutoHashMapUnmanaged([16]u8, i64) = .empty,
    instance_deadline_event_ns: std.AutoHashMapUnmanaged([16]u8, i64) = .empty,
    liveliness_changed: u64 = 0,
    data_fd: i32 = -1,
    waiters: usize = 0,
    listener: ?ReaderListener = null,
    /// Content-filter callback evaluated before a sample enters the queue.
    filter_context: ?*anyopaque = null,
    filter_fn: ?*const fn (context: ?*anyopaque, payload: []const u8) bool = null,
    /// ContentFilterProperty advertised in SEDP for this reader.
    content_filter_owned: content_filter.Owned = .{},
    content_filter_signature: ?[16]u8 = null,
    /// Set during delivery; consumed after unlocking.
    notify_pending: bool = false,
    wake_pending: bool = false,
    bench_expected_seq: u32 = 0,
    bench_have_seq: bool = false,
    unkeyed_seen: bool = false,
    // Status accounting (see `dds/status.zig`).
    status_pending: u32 = 0,
    /// Statuses changed since the last read, regardless of the mask.
    status_changed: u32 = 0,
    /// Statuses allowed to trigger the listener/StatusCondition.
    status_mask: u32 = status.all_mask,
    matched_total: u64 = 0,
    matched_total_last_read: u64 = 0,
    matched_current_last_read: i64 = 0,
    /// Instance handle of the endpoint that matched or unmatched last.
    matched_last_handle: [16]u8 = [_]u8{0} ** 16,
    deadline_missed_last_read: u64 = 0,
    liveliness_alive: u64 = 0,
    liveliness_not_alive: u64 = 0,
    liveliness_alive_last_read: i64 = 0,
    liveliness_not_alive_last_read: i64 = 0,
    sample_rejected: u64 = 0,
    sample_rejected_last_read: u64 = 0,
    /// DDS SampleRejectedStatus detail for the most recent rejection.
    sample_rejected_last_reason: status.SampleRejectedReason = .not_rejected,
    sample_rejected_last_handle: [16]u8 = [_]u8{0} ** 16,
    sample_lost: u64 = 0,
    sample_lost_last_read: u64 = 0,
    incompatible: std.ArrayListUnmanaged(types.Guid) = .empty,
    incompatible_count: u64 = 0,
    incompatible_last_read: u64 = 0,
    incompatible_policy: u32 = 0,
    /// DDS-Security reader key material, created when security is enabled.
    security: ?security_endpoint.ReaderState = null,

    /// Read and clear the reader's accumulated status changes.
    pub fn readStatus(self: *LocalReader) status.ReaderStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked();
        self.matched_total_last_read = self.matched_total;
        self.matched_current_last_read = @intCast(self.matched.items.len);
        self.deadline_missed_last_read = self.deadline_missed;
        self.liveliness_alive_last_read = @intCast(self.liveliness_alive);
        self.liveliness_not_alive_last_read = @intCast(self.liveliness_not_alive);
        self.sample_rejected_last_read = self.sample_rejected;
        self.sample_lost_last_read = self.sample_lost;
        self.incompatible_last_read = self.incompatible_count;
        self.status_pending = 0;
        self.status_changed = 0;
        return out;
    }

    fn clearStatusBitLocked(self: *LocalReader, kind: status.StatusKind) void {
        const mask = status.bit(kind);
        self.status_pending &= ~mask;
        self.status_changed &= ~mask;
    }

    /// DDS `get_subscription_matched_status`.
    pub fn getSubscriptionMatchedStatus(self: *LocalReader) status.MatchedStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().subscription_matched;
        self.matched_total_last_read = self.matched_total;
        self.matched_current_last_read = @intCast(self.matched.items.len);
        self.clearStatusBitLocked(.subscription_matched);
        return out;
    }

    /// DDS `get_requested_deadline_missed_status`.
    pub fn getRequestedDeadlineMissedStatus(self: *LocalReader) status.DeadlineMissedStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().requested_deadline_missed;
        self.deadline_missed_last_read = self.deadline_missed;
        self.clearStatusBitLocked(.requested_deadline_missed);
        return out;
    }

    /// DDS `get_liveliness_changed_status`.
    pub fn getLivelinessChangedStatus(self: *LocalReader) status.LivelinessChangedStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().liveliness_changed;
        self.liveliness_alive_last_read = @intCast(self.liveliness_alive);
        self.liveliness_not_alive_last_read = @intCast(self.liveliness_not_alive);
        self.clearStatusBitLocked(.liveliness_changed);
        return out;
    }

    /// DDS `get_sample_rejected_status`.
    pub fn getSampleRejectedStatus(self: *LocalReader) status.SampleRejectedStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().sample_rejected;
        self.sample_rejected_last_read = self.sample_rejected;
        self.clearStatusBitLocked(.sample_rejected);
        return out;
    }

    /// DDS `get_sample_lost_status`.
    pub fn getSampleLostStatus(self: *LocalReader) status.CountStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().sample_lost;
        self.sample_lost_last_read = self.sample_lost;
        self.clearStatusBitLocked(.sample_lost);
        return out;
    }

    /// DDS `get_requested_incompatible_qos_status`.
    pub fn getRequestedIncompatibleQosStatus(self: *LocalReader) status.IncompatibleQosStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = self.buildStatusLocked().requested_incompatible_qos;
        self.incompatible_last_read = self.incompatible_count;
        self.clearStatusBitLocked(.requested_incompatible_qos);
        return out;
    }

    /// DDS `get_datareader_cache_status`.
    pub fn getDataReaderCacheStatus(self: *LocalReader) status.DataReaderCacheStatus {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return .{
            .sample_count = @intCast(self.queue.items.len - self.queue_head),
            .sample_count_peak = self.queue_peak,
        };
    }

    /// DDS `get_status_changes`: changed status bits without clearing them.
    pub fn statusChanges(self: *LocalReader) u32 {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.status_changed;
    }

    /// DDS `set_status_mask`: select which statuses trigger the listener and
    /// StatusCondition. Changed statuses remain visible through
    /// `statusChanges`/`readStatus`.
    pub fn setStatusMask(self: *LocalReader, mask: u32) void {
        self.participant.mutex.lock();
        self.status_mask = mask;
        self.status_pending = self.status_changed & mask;
        const wake = self.status_pending != 0 and self.waiters > 0 and self.data_fd >= 0;
        self.participant.mutex.unlock();
        if (wake) {
            const one: u64 = 1;
            _ = std.os.linux.write(self.data_fd, std.mem.asBytes(&one), @sizeOf(u64));
        }
    }

    pub fn statusMask(self: *LocalReader) u32 {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.status_mask;
    }

    /// Snapshot the reader status without clearing pending bits. The
    /// participant mutex must be held.
    pub fn buildStatusLocked(self: *LocalReader) status.ReaderStatus {
        const current_matched: i64 = @intCast(self.matched.items.len);
        const alive: i64 = @intCast(self.liveliness_alive);
        const not_alive: i64 = @intCast(self.liveliness_not_alive);
        return .{
            .subscription_matched = .{
                .total_count = self.matched_total,
                .total_count_change = self.matched_total - self.matched_total_last_read,
                .current_count = @intCast(current_matched),
                .current_count_change = current_matched - self.matched_current_last_read,
                .last_handle = self.matched_last_handle,
            },
            .requested_deadline_missed = .{
                .total_count = self.deadline_missed,
                .total_count_change = self.deadline_missed - self.deadline_missed_last_read,
                .last_instance_handle = self.last_deadline_handle,
            },
            .liveliness_changed = .{
                .alive_count = @intCast(alive),
                .not_alive_count = @intCast(not_alive),
                .alive_count_change = alive - self.liveliness_alive_last_read,
                .not_alive_count_change = not_alive - self.liveliness_not_alive_last_read,
            },
            .sample_rejected = .{
                .total_count = self.sample_rejected,
                .total_count_change = self.sample_rejected - self.sample_rejected_last_read,
                .last_reason = self.sample_rejected_last_reason,
                .last_instance_handle = self.sample_rejected_last_handle,
            },
            .sample_lost = .{
                .total_count = self.sample_lost,
                .total_count_change = self.sample_lost - self.sample_lost_last_read,
            },
            .requested_incompatible_qos = .{
                .total_count = self.incompatible_count,
                .total_count_change = self.incompatible_count - self.incompatible_last_read,
                .last_policy_id = self.incompatible_policy,
            },
            .pending = self.status_pending,
        };
    }

    const Ranks = @import("reader/ranks.zig").Ranks;

    fn ranksOf(self: *const LocalReader, index: usize) Ranks {
        return @import("reader/ranks.zig").calculate(self.queue.items, self.queue_head, index, self.unkeyed_queued, &self.instance_generation);
    }

    /// Enqueue a sample delivered through the same-host IPC fast path.
    /// `payload` is copied into the reader arena.
    pub fn enqueueLocal(
        self: *LocalReader,
        payload: []const u8,
        sn: types.SequenceNumber,
        writer_guid: types.Guid,
        timestamp: types.Timestamp,
        related_identity: ?types.SampleIdentity,
    ) !void {
        const one = [_]LocalSample{.{
            .payload = payload,
            .sn = sn,
            .writer_guid = writer_guid,
            .timestamp = timestamp,
            .related_identity = related_identity,
        }};
        _ = self.enqueueLocalBatch(&one);
    }

    /// Queue several local samples with one participant lock. Returns the
    /// number queued; reliable duplicates are skipped individually.
    pub fn enqueueLocalBatch(self: *LocalReader, samples: []const LocalSample) usize {
        return self.participant.deliverLocalSamples(samples);
    }

    pub fn requestIpcAnnouncement(self: *LocalReader) void {
        self.ipc_announcement_pending.store(true, .release);
        self.participant.ipc_announcement_pending.store(true, .release);
    }

    /// One zero-copy sample taken from the shared-memory fast path. `sample`
    /// owns a block reference; `offset`/`len` select the DDS payload inside
    /// `sample.payload` (which carries the IPC envelope or batch).
    pub const LocalReceived = struct {
        sample: ipc.shm.topic.Received,
        offset: usize,
        len: usize,
        sn: types.SequenceNumber,
        writer_guid: types.Guid,
        timestamp: types.Timestamp,
        related_identity: ?types.SampleIdentity,
        inline_qos: []const u8 = &.{},
        has_key: bool = false,
    };

    /// Queue one zero-copy sample. The reader takes ownership of `sample`:
    /// it is released here when the reader is disabled, the sample is a
    /// reliable duplicate, or the queue cannot grow.
    pub fn enqueueLocalReceived(
        self: *LocalReader,
        sample: ipc.shm.topic.Received,
        offset: usize,
        len: usize,
        sn: types.SequenceNumber,
        writer_guid: types.Guid,
        timestamp: types.Timestamp,
        related_identity: ?types.SampleIdentity,
    ) usize {
        const one = [_]LocalReceived{.{
            .sample = sample,
            .offset = offset,
            .len = len,
            .sn = sn,
            .writer_guid = writer_guid,
            .timestamp = timestamp,
            .related_identity = related_identity,
        }};
        return self.enqueueLocalReceivedBatch(&one);
    }

    /// Queue zero-copy samples with one participant lock. The reader takes
    /// ownership of every entry: queued samples keep the block alive until
    /// they are taken, skipped ones are released here.
    pub fn enqueueLocalReceivedBatch(self: *LocalReader, samples: []const LocalReceived) usize {
        return self.participant.deliverLocalReceived(samples);
    }

    pub fn noteQueued(self: *LocalReader, key: ?[16]u8) void {
        if (key) |k| {
            const gop = self.instance_counts.getOrPut(self.participant.gpa, k) catch return;
            if (!gop.found_existing) {
                gop.value_ptr.* = 0;
                self.queued_instances += 1;
            }
            gop.value_ptr.* += 1;
        } else {
            self.unkeyed_queued += 1;
        }
    }

    /// Remove a dead instance once its last queued sample is gone. DDS keeps
    /// an instance in the reader until it is no longer alive and all its
    /// samples have been taken; a later sample then starts a new instance.
    fn dropInstanceLocked(self: *LocalReader, hash: [16]u8) void {
        const gpa = self.participant.gpa;
        _ = self.instances.remove(hash);
        _ = self.instance_generation.remove(hash);
        _ = self.instance_state_since.remove(hash);
        _ = self.instance_disposed_generations.remove(hash);
        _ = self.instance_no_writers_generations.remove(hash);
        _ = self.instance_owner.remove(hash);
        _ = self.instance_last_delivery_ns.remove(hash);
        _ = self.instance_last_source.remove(hash);
        _ = self.instance_last_receive_ns.remove(hash);
        _ = self.instance_deadline_event_ns.remove(hash);
        if (self.instance_keys.fetchRemove(hash)) |removed| gpa.free(removed.value);
    }

    pub fn noteRemoved(self: *LocalReader, key: ?[16]u8) void {
        if (key) |k| {
            if (self.instance_counts.getPtr(k)) |count| {
                if (count.* > 1) {
                    count.* -= 1;
                } else {
                    _ = self.instance_counts.remove(k);
                    if (self.queued_instances > 0) self.queued_instances -= 1;
                    const state = self.instances.get(k) orelse return;
                    if (state != .alive) self.dropInstanceLocked(k);
                }
            }
        } else if (self.unkeyed_queued > 0) {
            self.unkeyed_queued -= 1;
        }
    }

    /// Resource-limit check for a sample about to enter the queue. A zero
    /// limit means unlimited.
    pub fn rejectionReasonLocked(self: *LocalReader, key: ?[16]u8) status.SampleRejectedReason {
        const limits = self.qos.resource_limits;
        if (key) |k| {
            const count = self.instance_counts.get(k) orelse 0;
            if (limits.max_samples_per_instance != 0 and count >= limits.max_samples_per_instance)
                return .rejected_by_samples_per_instance_limit;
            if (count == 0 and limits.max_instances != 0 and self.queued_instances >= limits.max_instances)
                return .rejected_by_instances_limit;
        } else {
            if (limits.max_samples_per_instance != 0 and self.unkeyed_queued >= limits.max_samples_per_instance)
                return .rejected_by_samples_per_instance_limit;
            if (self.unkeyed_queued == 0 and limits.max_instances != 0 and self.queued_instances >= limits.max_instances)
                return .rejected_by_instances_limit;
        }
        return .not_rejected;
    }

    /// Drop all queued samples and reclaim the arena.
    pub fn clearQueueLocked(self: *LocalReader) void {
        self.recycleOwnedRangeLocked(self.queue_head, self.queue.items.len);
        self.queue.clearRetainingCapacity();
        self.arena.clearRetainingCapacity();
        self.queue_head = 0;
        self.resetInstanceCounts();
        self.publishQueueStateLocked();
    }

    /// Obtain a recycled zero-copy slot. The participant mutex must be held.
    pub fn acquireIpcSampleLocked(self: *LocalReader) ?*IpcHolder {
        return self.participant.acquireIpcSampleLocked();
    }

    pub fn releaseIpcSampleLocked(self: *LocalReader, slot: *IpcHolder) void {
        self.participant.releaseIpcSampleLocked(slot);
    }

    /// Release payload storage owned by a queue entry that is being dropped:
    /// a pooled heap buffer or a shared-memory block reference. The
    /// participant mutex must be held for the pool path.
    fn releaseQueuedPayload(self: *LocalReader, entry: *QueuedSample) void {
        if (entry.owned) |buf| {
            self.participant.recycleSampleBufferLocked(buf);
            entry.owned = null;
        }
        if (entry.ipc) |slot| {
            self.releaseIpcSampleLocked(slot);
            entry.ipc = null;
        }
    }

    /// Return payloads owned by queue entries in `[start, end)`. The
    /// participant mutex must be held.
    fn recycleOwnedRangeLocked(self: *LocalReader, start: usize, end: usize) void {
        for (self.queue.items[start..end]) |*entry| self.releaseQueuedPayload(entry);
    }

    /// Payload bytes for a queue entry, whether they live in the reader arena,
    /// in a heap buffer owned by the entry, or in a zero-copy shared-memory
    /// block (`offset`/`len` are relative to the IPC envelope).
    fn entryPayload(self: *const LocalReader, entry: QueuedSample) []const u8 {
        if (entry.ipc) |slot| return slot.sample.payload[entry.offset..][0..entry.len];
        if (entry.owned) |buf| return buf[0..entry.len];
        return self.arena.items[entry.offset .. entry.offset + entry.len];
    }

    /// Drop `count` entries from the front of the queue, recycling owned
    /// buffers. The participant mutex must be held.
    pub fn discardQueuePrefixLocked(self: *LocalReader, count: usize) void {
        const end = @min(self.queue_head + count, self.queue.items.len);
        self.recycleOwnedRangeLocked(self.queue_head, end);
        self.queue_head = end;
    }

    pub fn resetInstanceCounts(self: *LocalReader) void {
        self.instance_counts.clearRetainingCapacity();
        self.unkeyed_queued = 0;
        self.queued_instances = 0;
        // The queue is empty, so every dead instance can be removed now.
        while (true) {
            var found: ?[16]u8 = null;
            var it = self.instances.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .alive) {
                    found = entry.key_ptr.*;
                    break;
                }
            }
            const hash = found orelse break;
            self.dropInstanceLocked(hash);
        }
    }

    /// Publish the queue emptiness hint used by the lock-free take fast path.
    pub fn publishQueueStateLocked(self: *LocalReader) void {
        const live: u64 = @intCast(self.queue.items.len - self.queue_head);
        if (live > self.queue_peak) self.queue_peak = live;
        self.queue_nonempty.store(self.queue_head < self.queue.items.len, .release);
    }

    /// Drop samples whose instance has been disposed or unregistered longer
    /// than READER_DATA_LIFECYCLE allows. The participant mutex must be held.
    fn purgeExpiredLocked(self: *LocalReader, now: i64) void {
        const disposed_delay = self.qos.reader_data_lifecycle.autopurge_disposed_samples_delay;
        const nowriter_delay = self.qos.reader_data_lifecycle.autopurge_nowriter_samples_delay;
        if (disposed_delay.isInfinite() and nowriter_delay.isInfinite()) return;
        var write_index = self.queue_head;
        var read_index = self.queue_head;
        while (read_index < self.queue.items.len) : (read_index += 1) {
            const entry = self.queue.items[read_index];
            var purge = false;
            if (entry.key_hash) |hash| {
                if (self.instances.get(hash)) |state| {
                    const delay = switch (state) {
                        .alive => types.Duration.infinite,
                        .disposed => disposed_delay,
                        .unregistered => nowriter_delay,
                    };
                    if (!delay.isInfinite()) {
                        const since = self.instance_state_since.get(hash) orelse now;
                        purge = now - since >= delay.toNanos();
                    }
                }
            }
            if (purge) {
                self.releaseQueuedPayload(&self.queue.items[read_index]);
                self.noteRemoved(entry.key_hash);
                continue;
            }
            self.queue.items[write_index] = entry;
            write_index += 1;
        }
        self.queue.items.len = write_index;
        if (self.queue_head >= self.queue.items.len) {
            self.clearQueueLocked();
        } else {
            self.maybeCompactLocked();
        }
        self.publishQueueStateLocked();
    }

    /// Purge on access, throttled so a busy reader does not rescan the queue
    /// for every sample. Reads the clock only when a lifecycle delay is
    /// configured and `now_hint` is not already available.
    pub fn maybePurgeExpiredLocked(self: *LocalReader, now_hint: ?i64) void {
        const lifecycle = self.qos.reader_data_lifecycle;
        if (lifecycle.autopurge_disposed_samples_delay.isInfinite() and
            lifecycle.autopurge_nowriter_samples_delay.isInfinite()) return;
        const now = now_hint orelse types.monotonicNanos();
        if (now - self.last_purge_ns < 10 * std.time.ns_per_ms) return;
        self.last_purge_ns = now;
        self.purgeExpiredLocked(now);
    }

    /// Take ownership of the oldest sample. The caller frees `payload`.
    pub fn take(self: *LocalReader, gpa: std.mem.Allocator) ?ReceivedSample {
        if (!self.isEnabled()) return null;
        if (!application_poll_mod.readyForTake(self, false)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        if (self.queue_head >= self.queue.items.len) return null;
        var entry = self.queue.items[self.queue_head];
        const ranks = self.ranksOf(self.queue_head);
        // Always return a buffer allocated with the caller's allocator; an
        // owned heap buffer comes from the participant's allocator and is
        // recycled after the copy.
        const copy = gpa.dupe(u8, self.entryPayload(entry)) catch return null;
        self.releaseQueuedPayload(&entry);
        self.noteRemoved(entry.key_hash);
        self.queue_head += 1;
        if (self.queue_head == self.queue.items.len) {
            self.clearQueueLocked();
        }
        self.publishQueueStateLocked();
        self.participant.application_poll.noteTakeFor(self, entry.len);
        return .{
            .sn = entry.sn,
            .writer_guid = entry.writer_guid,
            .payload = copy,
            .valid = entry.valid,
            .instance_state = entry.instance_state,
            .key_hash = entry.key_hash,
            .timestamp = entry.timestamp,
            .sample_state = if (entry.read) .read else .not_read,
            .view_state = if (entry.view_new) .new else .not_new,
            .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
            .disposed_generation_count = entry.disposed_generations,
            .no_writers_generation_count = entry.no_writers_generations,
            .sample_rank = ranks.sample,
            .instance_rank = ranks.instance,
            .generation_rank = ranks.generation,
            .absolute_generation_rank = ranks.absolute_generation,
            .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
            .related_sample_identity = entry.related_identity orelse .{},
        };
    }

    /// Copy one sample straight from the shared block into `buffer`. Only
    /// called for a single-threaded simple reader with an empty queue; a
    /// taken sample that does not fit or carries inline QoS is returned to
    /// the queue so the normal path preserves ordering.
    fn tryDirectTakeInto(self: *LocalReader, buffer: []u8) ?ReceivedSample {
        const bus = self.participant.local_bus orelse return null;
        var received = switch (bus.pollLocalUnlocked(self)) {
            .not_applicable, .empty => return null,
            .taken => |sample| sample,
        };
        const env = bus.parseEnvelope(&received) orelse {
            bus.enqueueTaken(self, received);
            return null;
        };
        if (env.inline_qos.len != 0 or env.payload_len > buffer.len) {
            bus.enqueueTaken(self, received);
            return null;
        }
        // Copy and release before the acceptance bookkeeping so the writer's
        // single direct block is free as early as possible; the acceptance
        // result still gates the sample, and a rejected copy is discarded.
        const payload_len = env.payload_len;
        @memcpy(buffer[0..payload_len], received.payload[env.payload_offset..][0..payload_len]);
        received.release();
        if (!self.participant.noteDirectLocalLocked(self, env.header.writer_guid, env.header.sn)) return null;
        const view_new = !self.unkeyed_seen;
        self.unkeyed_seen = true;
        self.participant.application_poll.noteTakeFor(self, payload_len);
        return .{
            .sn = env.header.sn,
            .writer_guid = env.header.writer_guid,
            .payload = buffer[0..payload_len],
            .valid = true,
            .instance_state = .alive,
            .key_hash = null,
            .timestamp = env.header.timestamp,
            .sample_state = .not_read,
            .view_state = if (view_new) .new else .not_new,
            .instance_handle = [_]u8{0} ** 16,
            .disposed_generation_count = 0,
            .no_writers_generation_count = 0,
            .sample_rank = 0,
            .instance_rank = 0,
            .generation_rank = 0,
            .absolute_generation_rank = 0,
            .sample_identity = .{ .writer_guid = env.header.writer_guid, .sequence_number = env.header.sn },
            .related_sample_identity = env.related_identity orelse .{},
        };
    }

    /// Take the oldest sample into a caller-provided buffer. The returned
    /// payload borrows from `buffer`; the caller must not free it. Returns
    /// null when the queue is empty or the sample does not fit. This avoids a
    /// per-sample allocation in low-latency and high-throughput loops.
    pub fn takeInto(self: *LocalReader, buffer: []u8) ?ReceivedSample {
        if (!self.isEnabled()) return null;
        // Single-threaded simple readers take the shared block directly and
        // copy it into the caller's buffer instead of routing it through the
        // reader queue. Queued samples always win so ordering is preserved.
        if (!self.participant.reactorRunning() and self.participant.config.app_thread_data_poll and
            !self.queue_nonempty.load(.acquire) and self.canBypassLocalAcceptanceCached())
        {
            if (self.tryDirectTakeInto(buffer)) |sample| return sample;
        }
        if (!application_poll_mod.readyForTake(self, false)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        if (self.queue_head >= self.queue.items.len) return null;
        var entry = self.queue.items[self.queue_head];
        if (entry.len > buffer.len) return null;
        @memcpy(buffer[0..entry.len], self.entryPayload(entry));
        self.releaseQueuedPayload(&entry);
        const ranks = self.ranksOf(self.queue_head);
        self.noteRemoved(entry.key_hash);
        self.queue_head += 1;
        if (self.queue_head == self.queue.items.len) {
            self.clearQueueLocked();
        }
        self.publishQueueStateLocked();
        self.participant.application_poll.noteTakeFor(self, entry.len);
        return .{
            .sn = entry.sn,
            .writer_guid = entry.writer_guid,
            .payload = buffer[0..entry.len],
            .valid = entry.valid,
            .instance_state = entry.instance_state,
            .key_hash = entry.key_hash,
            .timestamp = entry.timestamp,
            .sample_state = if (entry.read) .read else .not_read,
            .view_state = if (entry.view_new) .new else .not_new,
            .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
            .disposed_generation_count = entry.disposed_generations,
            .no_writers_generation_count = entry.no_writers_generations,
            .sample_rank = ranks.sample,
            .instance_rank = ranks.instance,
            .generation_rank = ranks.generation,
            .absolute_generation_rank = ranks.absolute_generation,
            .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
            .related_sample_identity = entry.related_identity orelse .{},
        };
    }

    /// DDS loan-style take: up to `max_samples` payloads are returned as
    /// slices into the reader arena without copying or allocating per sample.
    /// The arena is detached from the reader for the duration of the loan, so
    /// later receives cannot move the borrowed bytes. Release the loan with
    /// `returnLoan` (or `Loan.deinit`).
    const DirectLoan = union(enum) {
        /// The fast path does not apply (QoS, listener, filter, reliable
        /// match, missing bus, or the bus lock was busy).
        not_applicable,
        /// The local subscription was drained and produced nothing; a later
        /// readyForTake call can skip its local poll.
        empty,
        taken: Loan,
    };

    /// Build a one-sample loan from a directly claimed block. The reader
    /// queue must be empty; the participant mutex is held by the caller
    /// except on the single-threaded unlocked path. Takes ownership of
    /// `received`; returns null (after releasing it) when storage is
    /// exhausted.
    fn buildDirectLoanLocked(self: *LocalReader, gpa: std.mem.Allocator, received_in: ipc.shm.topic.Received, env: anytype) ?Loan {
        var received = received_in;
        var storage: ?*LoanStorage = null;
        var samples: []LoanedSample = undefined;
        var held: []?*IpcHolder = undefined;
        if (self.acquireLoanStorage()) |st| {
            storage = st;
            st.ipc[0] = null;
            samples = st.samples[0..1];
            held = st.ipc[0..1];
        } else {
            samples = gpa.alloc(LoanedSample, 1) catch {
                received.release();
                return null;
            };
            held = gpa.alloc(?*IpcHolder, 1) catch {
                gpa.free(samples);
                received.release();
                return null;
            };
        }
        var loan = Loan{ .reader = self, .samples = samples, .storage = storage };
        // The direct path already owns the block, so keep it even for small
        // payloads: the loan is zero-copy at every size and the block is
        // released when the loan returns.
        const slot = self.acquireIpcSampleLocked() orelse {
            if (storage) |st| {
                self.releaseLoanStorage(st);
            } else {
                gpa.free(samples);
                gpa.free(held);
            }
            received.release();
            return null;
        };
        slot.sample = received;
        held[0] = slot;
        loan.ipc_held = held;
        const payload = received.payload[env.payload_offset..][0..env.payload_len];

        const view_new = !self.unkeyed_seen;
        self.unkeyed_seen = true;
        const queued_after: u32 = @intCast(self.queue.items.len - self.queue_head);
        samples[0] = .{
            .sn = env.header.sn,
            .writer_guid = env.header.writer_guid,
            .payload = payload,
            .valid = true,
            .instance_state = .alive,
            .key_hash = null,
            .timestamp = env.header.timestamp,
            .sample_state = .not_read,
            .view_state = if (view_new) .new else .not_new,
            .instance_handle = [_]u8{0} ** 16,
            .disposed_generation_count = 0,
            .no_writers_generation_count = 0,
            .sample_rank = queued_after,
            .instance_rank = 0,
            .generation_rank = 0,
            .absolute_generation_rank = 0,
            .sample_identity = .{ .writer_guid = env.header.writer_guid, .sequence_number = env.header.sn },
            .related_sample_identity = env.related_identity orelse .{},
        };
        self.participant.application_poll.noteTakeFor(self, env.payload_len);
        return loan;
    }

    /// True when the reader has exactly one matched writer and no filter,
    /// listener, ordering, deadline, lifespan or time-based-filter
    /// requirement, so a best-effort local sample can be queued without the
    /// generic acceptance pipeline. The participant mutex must be held (or
    /// the participant must be single-threaded).
    pub fn canBypassLocalAcceptance(self: *LocalReader) bool {
        if (self.with_key or self.qos.isReliable() or self.matched.items.len != 1) return false;
        if (self.listener != null or self.filter_fn != null or self.content_filter_signature != null or
            self.participant.config.listener != null) return false;
        if (self.subscriber_ref) |subscriber| if (subscriber.listener != null) return false;
        if (self.qos.presentation.coherent_access or self.qos.presentation.ordered_access or
            self.qos.ownership != .shared or self.qos.destination_order != .reception or
            self.qos.time_based_filter.toNanos() > 0 or !self.qos.deadline.isInfinite() or
            !self.qos.liveliness.lease_duration.isInfinite()) return false;
        if (self.reliable_matched.load(.monotonic) != 0) return false;
        return self.participant.simpleLocalReaderLocked(self);
    }

    /// Cached predicate for the single-threaded take paths. Readers that can
    /// be reconfigured through a subscriber are not cached.
    pub fn canBypassLocalAcceptanceCached(self: *LocalReader) bool {
        if (self.participant.reactorRunning() or self.subscriber_ref != null) {
            return self.canBypassLocalAcceptance();
        }
        const epoch = self.participant.reader_bypass_epoch.load(.monotonic);
        if (self.bypass_epoch == epoch and !self.participant.delivery_cache_dirty) {
            return self.bypass_value;
        }
        self.bypass_value = self.canBypassLocalAcceptance();
        self.bypass_epoch = epoch;
        return self.bypass_value;
    }

    fn enqueueEnvelope(self: *LocalReader, received: ipc.shm.topic.Received, env: anytype) void {
        const incoming = [_]LocalReceived{.{
            .sample = received,
            .offset = env.payload_offset,
            .len = env.payload_len,
            .sn = env.header.sn,
            .writer_guid = env.header.writer_guid,
            .timestamp = env.header.timestamp,
            .related_identity = env.related_identity,
            .inline_qos = env.inline_qos,
        }};
        _ = self.enqueueLocalReceivedBatch(&incoming);
    }

    /// Best-effort application-thread fast path: pop one sample straight from
    /// the local-bus subscription and return it as a loan without
    /// round-tripping through the reader queue. Reliable readers/writers,
    /// listeners and content filters keep the queue path where their
    /// bookkeeping lives.
    fn tryDirectLoan(self: *LocalReader, gpa: std.mem.Allocator) DirectLoan {
        if (!self.participant.config.app_thread_data_poll) return .not_applicable;
        if (self.participant.reactorRunning()) {
            self.participant.mutex.lock();
            const simple = self.canBypassLocalAcceptance();
            self.participant.mutex.unlock();
            if (!simple) return .not_applicable;
        } else if (!self.canBypassLocalAcceptanceCached()) return .not_applicable;
        const bus = self.participant.local_bus orelse return .not_applicable;

        // A single-threaded participant has no wake thread competing for the
        // local subscription, so the slot can be polled without the bus lock:
        // the direct block claim is a compare-exchange and the shared ring is
        // safe for one consumer. The reader queue is likewise only mutated by
        // this thread's application polling, so the loan build needs no
        // participant lock either. Non-direct topics fall back to the
        // bus/queue path only when the slot is missing or degraded.
        if (!self.participant.reactorRunning() and !bus.grow) {
            var received = switch (bus.pollLocalUnlocked(self)) {
                .not_applicable => return .not_applicable,
                .empty => return .empty,
                .taken => |sample| sample,
            };
            const env = bus.parseEnvelope(&received) orelse {
                bus.enqueueTaken(self, received);
                return .empty;
            };
            if (self.queue_head < self.queue.items.len or env.inline_qos.len != 0) {
                self.enqueueEnvelope(received, env);
                return .empty;
            }
            if (!self.participant.noteDirectLocalLocked(self, env.header.writer_guid, env.header.sn)) {
                received.release();
                return .empty;
            }
            var loan = self.buildDirectLoanLocked(gpa, received, env) orelse return .empty;
            loan.unlocked = true;
            return .{ .taken = loan };
        }

        const bound = bus.beginDirect(self) orelse return .not_applicable;
        self.participant.mutex.lock();

        var popped: ?ipc.shm.topic.Received = null;
        if (self.queue_head >= self.queue.items.len) popped = bus.popDirect(bound);
        const envelope = if (popped) |*sample| bus.parseEnvelope(sample) else null;
        if (envelope == null) {
            self.participant.mutex.unlock();
            bus.endDirect();
            if (popped) |sample| bus.enqueueTaken(self, sample);
            return .empty;
        }
        if (envelope.?.inline_qos.len != 0) {
            self.participant.mutex.unlock();
            bus.endDirect();
            self.enqueueEnvelope(popped.?, envelope.?);
            return .empty;
        }
        if (!self.participant.noteDirectLocalLocked(self, envelope.?.header.writer_guid, envelope.?.header.sn)) {
            if (popped) |*sample| sample.release();
            self.participant.mutex.unlock();
            bus.endDirect();
            return .empty;
        }
        const loan = self.buildDirectLoanLocked(gpa, popped.?, envelope.?) orelse {
            self.participant.mutex.unlock();
            bus.endDirect();
            return .empty;
        };
        self.participant.mutex.unlock();
        bus.endDirect();
        return .{ .taken = loan };
    }

    /// A zero-copy sample borrowed straight from the local subscription.
    /// The payload stays valid until `release`; no loan storage, arena,
    /// ipc-slot pool or participant lock is involved. Available only to a
    /// single-threaded participant (no reactor) with an empty reader queue;
    /// callers that get null should fall back to `takeLoan` so queued
    /// samples keep their order.
    pub const BorrowedSample = struct {
        received: ipc.shm.topic.Received,
        payload: []const u8,
        sn: types.SequenceNumber,
        writer_guid: types.Guid,
        timestamp: types.Timestamp,
        related_identity: ?types.SampleIdentity = null,

        pub fn release(self: *BorrowedSample) void {
            self.received.release();
        }
    };

    /// Take one sample without building a loan. This is the leanest
    /// zero-copy take: claim the direct block (or pop the shared ring),
    /// parse the envelope, and hand the payload back. The block is released
    /// by `BorrowedSample.release`.
    pub fn takeBorrowed(self: *LocalReader) ?BorrowedSample {
        if (!self.isEnabled()) return null;
        if (!self.participant.config.app_thread_data_poll) return null;
        if (self.participant.reactorRunning()) return null;
        if (!self.canBypassLocalAcceptanceCached()) return null;
        // Queued samples must go through `takeLoan` first so ordering is
        // preserved; a single-threaded participant only queues from its own
        // application polling, so this check cannot change under us.
        if (self.queue_nonempty.load(.acquire)) return null;
        const bus = self.participant.local_bus orelse return null;
        var received = switch (bus.pollLocalUnlocked(self)) {
            .not_applicable, .empty => return null,
            .taken => |sample| sample,
        };
        const env = bus.parseEnvelope(&received) orelse {
            bus.enqueueTaken(self, received);
            return null;
        };
        if (env.inline_qos.len != 0) {
            self.enqueueEnvelope(received, env);
            return null;
        }
        if (!self.participant.noteDirectLocalLocked(self, env.header.writer_guid, env.header.sn)) {
            received.release();
            return null;
        }
        self.participant.application_poll.noteTakeFor(self, env.payload_len);
        return .{
            .received = received,
            .payload = received.payload[env.payload_offset..][0..env.payload_len],
            .sn = env.header.sn,
            .writer_guid = env.header.writer_guid,
            .timestamp = env.header.timestamp,
            .related_identity = env.related_identity,
        };
    }

    pub fn takeLoan(self: *LocalReader, gpa: std.mem.Allocator, max_samples: usize) !Loan {
        if (!self.isEnabled()) return error.NotEnabled;
        if (max_samples == 0) return .{ .reader = self };
        // Best-effort app-polling fast path: take one sample straight from
        // the local-bus subscription instead of round-tripping through the
        // reader queue. Reliable readers, listeners, content filters and
        // reliable matched writers keep the queue path.
        if (max_samples == 1) {
            const local_checked = switch (self.tryDirectLoan(gpa)) {
                .taken => |loan| return loan,
                .empty => true,
                .not_applicable => false,
            };
            // Application-thread ingress before taking the participant mutex
            // (bus -> participant lock order). A drained direct attempt skips
            // the duplicate local poll.
            _ = application_poll_mod.readyForTake(self, local_checked);
        } else {
            _ = application_poll_mod.readyForTake(self, false);
        }
        // Empty polls are the common case while waiting; skip the participant
        // lock entirely and let the enqueue path publish `queue_nonempty`.
        if (!self.queue_nonempty.load(.acquire)) return .{ .reader = self };
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        if (self.queue_head >= self.queue.items.len) return .{ .reader = self };

        const available = self.queue.items.len - self.queue_head;
        const count = @min(available, max_samples);
        // One-sample loans reuse per-reader storage instead of allocating two
        // small arrays per take.
        var storage: ?*LoanStorage = null;
        var samples: []LoanedSample = undefined;
        if (count == 1) storage = self.acquireLoanStorage();
        errdefer if (storage) |st| self.releaseLoanStorage(st);
        if (storage) |st| {
            st.ipc[0] = null;
            samples = st.samples[0..1];
        } else {
            samples = try gpa.alloc(LoanedSample, count);
        }
        errdefer if (storage == null) gpa.free(samples);

        // The loan owns a private arena for copied payloads; the reader arena
        // stays in place for the remaining queue entries, so concurrent
        // enqueues cannot invalidate offsets.
        var loan_arena: std.ArrayListUnmanaged(u8) = .empty;
        errdefer loan_arena.deinit(gpa);
        var copied_bytes: usize = 0;
        var needs_ipc = false;
        for (self.queue.items[self.queue_head .. self.queue_head + count]) |entry| {
            if (entry.ipc != null) needs_ipc = true else copied_bytes += entry.len;
        }
        try loan_arena.ensureTotalCapacity(gpa, copied_bytes);
        // Small copied samples need no block references; allocating the
        // tracking array only for zero-copy loans removes one allocation
        // from the latency path.
        var ipc_held: []?*IpcHolder = &.{};
        if (needs_ipc) {
            if (storage) |st| {
                ipc_held = st.ipc[0..1];
            } else {
                ipc_held = try gpa.alloc(?*IpcHolder, count);
                @memset(ipc_held, null);
            }
        }
        errdefer if (ipc_held.len != 0 and storage == null) gpa.free(ipc_held);

        var taken_bytes: usize = 0;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const entry = &self.queue.items[self.queue_head];
            const ranks = self.ranksOf(self.queue_head);
            var payload: []const u8 = undefined;
            if (entry.ipc) |received| {
                // Zero-copy: keep the shared block and point at its payload.
                payload = self.entryPayload(entry.*);
                ipc_held[i] = received;
                entry.ipc = null;
            } else {
                const source = self.entryPayload(entry.*);
                const offset = loan_arena.items.len;
                loan_arena.appendSliceAssumeCapacity(source);
                payload = loan_arena.items[offset..][0..entry.len];
            }
            if (entry.owned) |buf| {
                entry.owned = null;
                self.participant.recycleSampleBufferLocked(buf);
            }
            samples[i] = .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = payload,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (entry.read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
            taken_bytes +|= payload.len;
            self.noteRemoved(entry.key_hash);
            // Keep the logical head in sync with the instance counts used
            // by ranksOf. All returned storage was reserved before this loop.
            self.queue_head += 1;
        }

        // The reader arena stays in place until the queue empties.
        if (self.queue_head >= self.queue.items.len) {
            self.clearQueueLocked();
        } else {
            self.publishQueueStateLocked();
        }
        self.participant.application_poll.noteTakeFor(self, taken_bytes);
        return .{ .reader = self, .samples = samples, .arena = loan_arena, .ipc_held = ipc_held, .storage = storage };
    }

    /// Release a loan returned by `takeLoan`, including any shared-memory
    /// block references held for zero-copy samples, and reclaim its detached
    /// arena.
    pub fn returnLoan(self: *LocalReader, loan: *Loan, gpa: std.mem.Allocator) void {
        if (loan.ipc_held.len != 0) {
            var any_held = false;
            for (loan.ipc_held) |maybe| {
                if (maybe != null) {
                    any_held = true;
                    break;
                }
            }
            if (any_held) {
                // A loan built by the unlocked single-threaded take already
                // owns the reader state; only take the participant lock when
                // a reactor thread has started since and could enqueue.
                const need_lock = !loan.unlocked or self.participant.reactorRunning();
                if (need_lock) self.participant.mutex.lock();
                for (loan.ipc_held) |maybe| {
                    if (maybe) |slot| self.releaseIpcSampleLocked(slot);
                }
                if (need_lock) self.participant.mutex.unlock();
            }
            if (loan.storage == null) gpa.free(loan.ipc_held);
        }
        loan.ipc_held = &.{};
        loan.arena.deinit(gpa);
        loan.arena = .empty;
        if (loan.storage) |st| {
            self.releaseLoanStorage(st);
            loan.storage = null;
        } else if (loan.samples.len != 0) {
            gpa.free(loan.samples);
        }
        loan.samples = &.{};
    }

    /// Read the oldest unread sample without removing it from the queue. The
    /// caller frees `payload`. `take` removes samples; `read` only marks them
    /// read so a subsequent `take` still returns them.
    pub fn read(self: *LocalReader, gpa: std.mem.Allocator) ?ReceivedSample {
        if (!self.isEnabled()) return null;
        if (!self.queue_nonempty.load(.acquire)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            const entry = &self.queue.items[i];
            if (entry.read) continue;
            const ranks = self.ranksOf(i);
            const copy = if (entry.owned) |buf|
                gpa.dupe(u8, buf[0..entry.len]) catch return null
            else
                gpa.dupe(u8, self.entryPayload(entry.*)) catch return null;
            const was_read = entry.read;
            entry.read = true;
            self.participant.application_poll.noteTakeFor(self, entry.len);
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (was_read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    /// Take the oldest sample that matches the DDS state masks and an
    /// optional content predicate, removing it from the queue.
    pub fn takeWithFilter(
        self: *LocalReader,
        gpa: std.mem.Allocator,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
        context: ?*anyopaque,
        predicate: ?*const fn (context: ?*anyopaque, payload: []const u8) bool,
    ) ?ReceivedSample {
        if (!self.queue_nonempty.load(.acquire)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            var entry = self.queue.items[i];
            if (!queuedSampleMatches(entry, sample_states, view_states, instance_states)) continue;
            if (predicate) |match| {
                const payload = self.entryPayload(entry);
                if (!match(context, payload)) continue;
            }
            const ranks = self.ranksOf(i);
            const copy = gpa.dupe(u8, self.entryPayload(entry)) catch return null;
            self.noteRemoved(entry.key_hash);
            _ = self.queue.orderedRemove(i);
            self.releaseQueuedPayload(&entry);
            if (self.queue_head == self.queue.items.len) {
                self.clearQueueLocked();
            } else {
                self.maybeCompactLocked();
            }
            self.publishQueueStateLocked();
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (entry.read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    /// Read the oldest sample that matches the DDS state masks and an
    /// optional content predicate without removing it from the queue. Unlike
    /// `read`, the sample state mask decides whether already-read samples are
    /// eligible.
    pub fn readWithFilter(
        self: *LocalReader,
        gpa: std.mem.Allocator,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
        context: ?*anyopaque,
        predicate: ?*const fn (context: ?*anyopaque, payload: []const u8) bool,
    ) ?ReceivedSample {
        if (!self.queue_nonempty.load(.acquire)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            const entry = &self.queue.items[i];
            if (!queuedSampleMatches(entry.*, sample_states, view_states, instance_states)) continue;
            if (predicate) |match| {
                const payload = self.entryPayload(entry.*);
                if (!match(context, payload)) continue;
            }
            const ranks = self.ranksOf(i);
            const copy = gpa.dupe(u8, self.entryPayload(entry.*)) catch return null;
            const was_read = entry.read;
            entry.read = true;
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (was_read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    fn sampleFromEntry(self: *LocalReader, entry: QueuedSample, payload: []u8, ranks: Ranks) ReceivedSample {
        _ = self;
        return .{
            .sn = entry.sn,
            .writer_guid = entry.writer_guid,
            .payload = payload,
            .valid = entry.valid,
            .instance_state = entry.instance_state,
            .key_hash = entry.key_hash,
            .timestamp = entry.timestamp,
            .sample_state = if (entry.read) .read else .not_read,
            .view_state = if (entry.view_new) .new else .not_new,
            .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
            .disposed_generation_count = entry.disposed_generations,
            .no_writers_generation_count = entry.no_writers_generations,
            .sample_rank = ranks.sample,
            .instance_rank = ranks.instance,
            .generation_rank = ranks.generation,
            .absolute_generation_rank = ranks.absolute_generation,
            .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
            .related_sample_identity = entry.related_identity orelse .{},
        };
    }

    /// DDS `take` with `max_samples` and the three state masks: remove and
    /// return up to `max_samples` matching samples. Release the result with
    /// `freeSamples`.
    pub fn takeMany(
        self: *LocalReader,
        gpa: std.mem.Allocator,
        max_samples: usize,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
    ) ![]ReceivedSample {
        if (!self.isEnabled()) return error.NotEnabled;
        if (max_samples == 0) return &.{};
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var out: std.ArrayList(ReceivedSample) = .empty;
        errdefer {
            for (out.items) |sample| gpa.free(sample.payload);
            out.deinit(gpa);
        }
        var index = self.queue_head;
        while (index < self.queue.items.len and out.items.len < max_samples) {
            var entry = self.queue.items[index];
            if (!queuedSampleMatches(entry, sample_states, view_states, instance_states)) {
                index += 1;
                continue;
            }
            const ranks = self.ranksOf(index);
            const copy = try gpa.dupe(u8, self.entryPayload(entry));
            errdefer gpa.free(copy);
            try out.append(gpa, self.sampleFromEntry(entry, copy, ranks));
            self.noteRemoved(entry.key_hash);
            _ = self.queue.orderedRemove(index);
            self.releaseQueuedPayload(&entry);
        }
        if (self.queue_head == self.queue.items.len) {
            self.clearQueueLocked();
        } else {
            self.maybeCompactLocked();
        }
        self.publishQueueStateLocked();
        return out.toOwnedSlice(gpa);
    }

    /// DDS `read` with `max_samples` and the three state masks: return copies
    /// of up to `max_samples` matching samples without removing them, marking
    /// them read. Release the result with `freeSamples`.
    pub fn readMany(
        self: *LocalReader,
        gpa: std.mem.Allocator,
        max_samples: usize,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
    ) ![]ReceivedSample {
        if (!self.isEnabled()) return error.NotEnabled;
        if (max_samples == 0) return &.{};
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var out: std.ArrayList(ReceivedSample) = .empty;
        errdefer {
            for (out.items) |sample| gpa.free(sample.payload);
            out.deinit(gpa);
        }
        var index = self.queue_head;
        while (index < self.queue.items.len and out.items.len < max_samples) {
            const entry = &self.queue.items[index];
            if (!queuedSampleMatches(entry.*, sample_states, view_states, instance_states)) {
                index += 1;
                continue;
            }
            const ranks = self.ranksOf(index);
            const copy = try gpa.dupe(u8, self.entryPayload(entry.*));
            errdefer gpa.free(copy);
            try out.append(gpa, self.sampleFromEntry(entry.*, copy, ranks));
            entry.read = true;
            index += 1;
        }
        return out.toOwnedSlice(gpa);
    }

    /// Release a slice returned by `takeMany` or `readMany`.
    pub fn freeSamples(gpa: std.mem.Allocator, samples: []ReceivedSample) void {
        for (samples) |sample| gpa.free(sample.payload);
        if (samples.len != 0) gpa.free(samples);
    }

    /// Number of samples currently queued for the application.
    pub fn queuedCount(self: *LocalReader) usize {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.queue.items.len - self.queue_head;
    }

    /// Check queued samples against DDS state masks. Bit assignments match
    /// `waitset.SampleStateMask`, `ViewStateMask` and `InstanceStateMask`.
    pub fn hasMatchingSample(self: *LocalReader, sample_states: u8, view_states: u8, instance_states: u8) bool {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            if (queuedSampleMatches(self.queue.items[i], sample_states, view_states, instance_states)) return true;
        }
        return false;
    }

    /// Like `hasMatchingSample`, but additionally evaluates a content-filter
    /// predicate on each matching payload. The predicate runs under the
    /// participant mutex and must not call back into the participant.
    pub fn hasMatchingQuery(
        self: *LocalReader,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
        context: ?*anyopaque,
        predicate: *const fn (context: ?*anyopaque, payload: []const u8) bool,
    ) bool {
        if (!self.queue_nonempty.load(.acquire)) return false;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            const entry = self.queue.items[i];
            if (!queuedSampleMatches(entry, sample_states, view_states, instance_states)) continue;
            const payload = self.entryPayload(entry);
            if (predicate(context, payload)) return true;
        }
        return false;
    }

    /// Take the oldest queued sample belonging to the keyed instance.
    pub fn takeInstance(self: *LocalReader, gpa: std.mem.Allocator, handle: [16]u8) ?ReceivedSample {
        if (!self.queue_nonempty.load(.acquire)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            var entry = self.queue.items[i];
            const hash = entry.key_hash orelse continue;
            if (!std.mem.eql(u8, &hash, &handle)) continue;
            const ranks = self.ranksOf(i);
            const copy = gpa.dupe(u8, self.entryPayload(entry)) catch return null;
            self.noteRemoved(entry.key_hash);
            _ = self.queue.orderedRemove(i);
            self.releaseQueuedPayload(&entry);
            if (self.queue_head == self.queue.items.len) {
                self.clearQueueLocked();
            } else {
                self.maybeCompactLocked();
            }
            self.publishQueueStateLocked();
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (entry.read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    /// Read the oldest unread sample belonging to the keyed instance without
    /// removing it from the queue.
    pub fn readInstance(self: *LocalReader, gpa: std.mem.Allocator, handle: [16]u8) ?ReceivedSample {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            const entry = &self.queue.items[i];
            if (entry.read) continue;
            const hash = entry.key_hash orelse continue;
            if (!std.mem.eql(u8, &hash, &handle)) continue;
            const ranks = self.ranksOf(i);
            const copy = gpa.dupe(u8, self.entryPayload(entry.*)) catch return null;
            const was_read = entry.read;
            entry.read = true;
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (was_read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    /// Take the next queued sample whose instance differs from `previous`
    /// (any instance when null). Used to iterate instances.
    pub fn takeNextInstance(self: *LocalReader, gpa: std.mem.Allocator, previous: ?[16]u8) ?ReceivedSample {
        if (!self.queue_nonempty.load(.acquire)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            var entry = self.queue.items[i];
            const handle: [16]u8 = entry.key_hash orelse [_]u8{0} ** 16;
            if (previous) |prev| {
                if (std.mem.eql(u8, &prev, &handle)) continue;
            }
            const ranks = self.ranksOf(i);
            const copy = gpa.dupe(u8, self.entryPayload(entry)) catch return null;
            self.noteRemoved(entry.key_hash);
            _ = self.queue.orderedRemove(i);
            self.releaseQueuedPayload(&entry);
            if (self.queue_head == self.queue.items.len) {
                self.clearQueueLocked();
            } else {
                self.maybeCompactLocked();
            }
            self.publishQueueStateLocked();
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (entry.read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    /// Read the next unread sample whose instance differs from `previous`
    /// without removing it from the queue.
    pub fn readNextInstance(self: *LocalReader, gpa: std.mem.Allocator, previous: ?[16]u8) ?ReceivedSample {
        if (!self.queue_nonempty.load(.acquire)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            const entry = &self.queue.items[i];
            if (entry.read) continue;
            const handle: [16]u8 = entry.key_hash orelse [_]u8{0} ** 16;
            if (previous) |prev| {
                if (std.mem.eql(u8, &prev, &handle)) continue;
            }
            const ranks = self.ranksOf(i);
            const copy = gpa.dupe(u8, self.entryPayload(entry.*)) catch return null;
            const was_read = entry.read;
            entry.read = true;
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (was_read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    /// DDS `take_next_instance_w_condition`: take the next sample whose
    /// instance differs from `previous` and matches the condition.
    pub fn takeNextInstanceWithCondition(
        self: *LocalReader,
        gpa: std.mem.Allocator,
        previous: ?[16]u8,
        condition: *const waitset.QueryCondition,
    ) ?ReceivedSample {
        if (!self.queue_nonempty.load(.acquire)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            var entry = self.queue.items[i];
            const handle: [16]u8 = entry.key_hash orelse [_]u8{0} ** 16;
            if (previous) |prev| {
                if (std.mem.eql(u8, &prev, &handle)) continue;
            }
            if (!queuedSampleMatches(entry, condition.sample_states, condition.view_states, condition.instance_states)) continue;
            if (!condition.predicate(condition.context, self.entryPayload(entry))) continue;
            const ranks = self.ranksOf(i);
            const copy = gpa.dupe(u8, self.entryPayload(entry)) catch return null;
            self.noteRemoved(entry.key_hash);
            _ = self.queue.orderedRemove(i);
            self.releaseQueuedPayload(&entry);
            if (self.queue_head == self.queue.items.len) {
                self.clearQueueLocked();
            } else {
                self.maybeCompactLocked();
            }
            self.publishQueueStateLocked();
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (entry.read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    /// DDS `read_next_instance_w_condition`: non-destructive variant.
    pub fn readNextInstanceWithCondition(
        self: *LocalReader,
        gpa: std.mem.Allocator,
        previous: ?[16]u8,
        condition: *const waitset.QueryCondition,
    ) ?ReceivedSample {
        if (!self.queue_nonempty.load(.acquire)) return null;
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.maybePurgeExpiredLocked(null);
        var i = self.queue_head;
        while (i < self.queue.items.len) : (i += 1) {
            const entry = &self.queue.items[i];
            if (entry.read) continue;
            const handle: [16]u8 = entry.key_hash orelse [_]u8{0} ** 16;
            if (previous) |prev| {
                if (std.mem.eql(u8, &prev, &handle)) continue;
            }
            if (!queuedSampleMatches(entry.*, condition.sample_states, condition.view_states, condition.instance_states)) continue;
            if (!condition.predicate(condition.context, self.entryPayload(entry.*))) continue;
            const ranks = self.ranksOf(i);
            const copy = gpa.dupe(u8, self.entryPayload(entry.*)) catch return null;
            const was_read = entry.read;
            entry.read = true;
            return .{
                .sn = entry.sn,
                .writer_guid = entry.writer_guid,
                .payload = copy,
                .valid = entry.valid,
                .instance_state = entry.instance_state,
                .key_hash = entry.key_hash,
                .timestamp = entry.timestamp,
                .sample_state = if (was_read) .read else .not_read,
                .view_state = if (entry.view_new) .new else .not_new,
                .instance_handle = entry.key_hash orelse [_]u8{0} ** 16,
                .disposed_generation_count = entry.disposed_generations,
                .no_writers_generation_count = entry.no_writers_generations,
                .sample_rank = ranks.sample,
                .instance_rank = ranks.instance,
                .generation_rank = ranks.generation,
                .absolute_generation_rank = ranks.absolute_generation,
                .sample_identity = .{ .writer_guid = entry.writer_guid, .sequence_number = entry.sn },
                .related_sample_identity = entry.related_identity orelse .{},
            };
        }
        return null;
    }

    /// Discard and count all queued samples without allocating or decoding.
    pub fn drainCount(self: *LocalReader, gpa: std.mem.Allocator) usize {
        // A polling consumer calls this in a tight loop; taking the
        // participant mutex while the queue is empty would contend with the
        // receive thread on every iteration.
        if (!self.queue_nonempty.load(.acquire)) return 0;
        var stack_buf: [8][]u8 = undefined;
        var stack_count: usize = 0;
        var heap_buf: ?std.ArrayListUnmanaged([]u8) = null;
        defer if (heap_buf) |*heap| heap.deinit(gpa);
        var count: usize = 0;
        self.participant.mutex.lock();
        {
            defer self.participant.mutex.unlock();
            count = self.queue.items.len - self.queue_head;
            for (self.queue.items[self.queue_head..]) |*entry| {
                if (entry.ipc) |slot| {
                    self.releaseIpcSampleLocked(slot);
                    entry.ipc = null;
                }
                const buf = entry.owned orelse continue;
                if (stack_count < stack_buf.len) {
                    stack_buf[stack_count] = buf;
                    stack_count += 1;
                } else {
                    if (heap_buf == null) heap_buf = .empty;
                    heap_buf.?.append(gpa, buf) catch self.participant.recycleSampleBufferLocked(buf);
                }
            }
            self.queue.clearRetainingCapacity();
            self.arena.clearRetainingCapacity();
            self.queue_head = 0;
            self.resetInstanceCounts();
            self.publishQueueStateLocked();
        }
        // Recycle outside the mutex: a large backlog would otherwise keep the
        // receive thread off the lock for the whole scan.
        if (stack_count != 0 or (heap_buf != null and heap_buf.?.items.len != 0)) {
            self.participant.mutex.lock();
            for (stack_buf[0..stack_count]) |buf| self.participant.recycleSampleBufferLocked(buf);
            if (heap_buf) |*heap| {
                for (heap.items) |buf| self.participant.recycleSampleBufferLocked(buf);
            }
            self.participant.mutex.unlock();
        }
        return count;
    }

    /// DDS `get_instance_handle`: the reader's 16-byte entity handle.
    pub fn instanceHandle(self: *LocalReader) [16]u8 {
        return self.guid.toBytes();
    }

    /// DDS `get_statuscondition`: a StatusCondition bound to this reader.
    pub fn statusCondition(self: *LocalReader) waitset.StatusCondition {
        return waitset.StatusCondition.initReader(self);
    }

    /// Return a copy of the current listener, if any.
    pub fn getListener(self: *LocalReader) ?ReaderListener {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.listener;
    }

    pub fn setListener(self: *LocalReader, listener: ReaderListener) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.listener = listener;
        self.participant.bumpReaderBypassEpoch();
    }

    pub fn clearListener(self: *LocalReader) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.listener = null;
        self.participant.bumpReaderBypassEpoch();
    }

    /// DDS `enable`: announce the reader and join matching. A reader created
    /// with EntityFactory.autoenable disabled starts disabled.
    pub fn enable(self: *LocalReader) !void {
        return self.participant.enableReader(self);
    }

    pub fn isEnabled(self: *LocalReader) bool {
        return self.enabled.load(.acquire);
    }

    pub fn getQos(self: *const LocalReader) qos.ReaderQos {
        return self.qos;
    }

    /// Domain participant that owns this reader.
    pub fn getParticipant(self: *const LocalReader) *participant_mod.Participant {
        return self.participant;
    }

    /// DDS `create_readcondition` with explicit state masks.
    pub fn createReadCondition(
        self: *LocalReader,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
    ) waitset.ReadCondition {
        return waitset.ReadCondition.initWithMasks(self, sample_states, view_states, instance_states);
    }

    /// Subscriber entity this reader was created through, if any.
    pub fn getSubscriber(self: *LocalReader) ?*participant_mod.Subscriber {
        return self.subscriber_ref;
    }

    /// TopicDescription this reader was created on, if any.
    pub fn getTopicDescription(self: *LocalReader) ?participant_mod.TopicDescription {
        if (self.cft_ref) |cft| return .{ .content_filtered_topic = cft };
        if (self.topic_ref) |local_topic| return .{ .topic = local_topic };
        return null;
    }

    /// Update the reader QoS and re-announce the endpoint.
    pub fn setQos(self: *LocalReader, new_qos: qos.ReaderQos) !void {
        return self.participant.setReaderQos(self, new_qos);
    }

    /// Install or clear the content-filter callback. The callback runs on the
    /// participant event thread with the participant mutex held and must not
    /// call back into the participant.
    pub fn setFilter(
        self: *LocalReader,
        context: ?*anyopaque,
        callback: ?*const fn (context: ?*anyopaque, payload: []const u8) bool,
    ) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.filter_context = context;
        self.filter_fn = callback;
        self.participant.bumpReaderBypassEpoch();
    }

    /// Advertise the SQL filter expression applied by this reader through
    /// PID_CONTENT_FILTER_PROPERTY and re-announce the endpoint.
    pub fn setContentFilter(
        self: *LocalReader,
        expression: []const u8,
        parameters: []const []const u8,
    ) !void {
        const gpa = self.participant.gpa;
        var name_buf: [256]u8 = undefined;
        const filtered_name = std.fmt.bufPrint(&name_buf, "{s}_filtered", .{self.topic_name}) catch self.topic_name;
        var owned = try content_filter.Owned.init(gpa, .{
            .content_filtered_topic_name = filtered_name,
            .related_topic_name = self.topic_name,
            .filter_class_name = "DDSSQL",
            .filter_expression = expression,
            .expression_parameters = parameters,
        });
        errdefer owned.deinit(gpa);
        const sig = content_filter.signature(owned.view());

        self.participant.mutex.lock();
        var old = self.content_filter_owned;
        self.content_filter_owned = owned;
        self.content_filter_signature = sig;
        self.participant.bumpReaderBypassEpoch();
        self.participant.mutex.unlock();

        old.deinit(gpa);
        self.participant.reannounceReader(self);
    }

    /// Install or clear the typed filter refresh hook used by a
    /// ContentFilteredTopic reader.
    pub fn setContentFilterRefresh(
        self: *LocalReader,
        context: ?*anyopaque,
        callback: ?*const fn (context: ?*anyopaque) void,
    ) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.cft_refresh_context = context;
        self.cft_refresh_fn = callback;
    }

    /// Attach this reader to a ContentFilteredTopic: advertise the
    /// description's name, expression and parameters through
    /// PID_CONTENT_FILTER_PROPERTY and re-announce the endpoint.
    pub fn setContentFilteredTopic(
        self: *LocalReader,
        cft: *content_filtered_topic_mod.ContentFilteredTopic,
    ) !void {
        const gpa = self.participant.gpa;
        var owned = try content_filter.Owned.init(gpa, .{
            .content_filtered_topic_name = cft.name,
            .related_topic_name = cft.related_topic.name,
            .filter_class_name = "DDSSQL",
            .filter_expression = cft.expression,
            .expression_parameters = cft.parameters,
        });
        errdefer owned.deinit(gpa);
        const sig = content_filter.signature(owned.view());

        self.participant.mutex.lock();
        var old = self.content_filter_owned;
        self.content_filter_owned = owned;
        self.content_filter_signature = sig;
        self.participant.bumpReaderBypassEpoch();
        self.participant.mutex.unlock();

        old.deinit(gpa);
        self.participant.reannounceReader(self);
    }

    /// Remove the advertised content filter and re-announce the endpoint.
    pub fn clearContentFilter(self: *LocalReader) void {
        const gpa = self.participant.gpa;
        self.participant.mutex.lock();
        var old = self.content_filter_owned;
        self.content_filter_owned = .{};
        self.content_filter_signature = null;
        self.participant.bumpReaderBypassEpoch();
        self.participant.mutex.unlock();
        old.deinit(gpa);
        self.participant.reannounceReader(self);
    }

    /// Current advertised content filter, if any.
    pub fn contentFilter(self: *const LocalReader) ?content_filter.Property {
        if (self.content_filter_owned.filter_expression.len == 0) return null;
        return self.content_filter_owned.view();
    }

    /// Block until data is queued or the timeout expires. Requires the
    /// participant event loop to be running (or another thread calling step).
    pub fn waitForData(self: *LocalReader, timeout_ms: i32) bool {
        const infinite = timeout_ms < 0;
        const deadline = types.monotonicNanos() + @as(i64, timeout_ms) * std.time.ns_per_ms;
        self.participant.mutex.lock();
        self.waiters += 1;
        const initially_has = self.queue_head < self.queue.items.len;
        self.participant.mutex.unlock();
        defer {
            self.participant.mutex.lock();
            self.waiters -= 1;
            self.participant.mutex.unlock();
        }
        if (initially_has) return true;
        // Application-thread polling: the waiting thread owns the user-unicast
        // sockets for the whole call, so the event thread never hands samples
        // across threads. Wake the event loop once so it rebuilds its poll set
        // without the user sockets before the first reply can arrive.
        const app_poll = self.participant.config.app_thread_data_poll and
            self.participant.application_poll.enabled();
        // Low-latency mode: spin on the queue before paying for a poll/wakeup.
        // The spin is bounded by `Config.spin_us` and the caller's timeout.
        // The lock-free emptiness hint keeps the spin loop off the participant
        // mutex, so it does not contend with the event thread enqueueing.
        const spin_ns = reactor_loop_mod.spinNanoseconds(self.participant.config.spin_us, 1_000_000);
        if (spin_ns > 0) {
            _ = self.spinning_waiters.fetchAdd(1, .acq_rel);
            defer _ = self.spinning_waiters.fetchSub(1, .acq_rel);
            const spin_start = types.monotonicNanos();
            while (true) {
                if (app_poll) _ = self.participant.pollUserData();
                if (self.queue_nonempty.load(.acquire)) {
                    self.participant.mutex.lock();
                    const has = self.queue_head < self.queue.items.len;
                    self.participant.mutex.unlock();
                    if (has) return true;
                }
                const now = types.monotonicNanos();
                if (now - spin_start >= spin_ns) break;
                if (!infinite and now >= deadline) return false;
                std.atomic.spinLoopHint();
            }
        }
        while (true) {
            if (self.queue_nonempty.load(.acquire)) {
                self.participant.mutex.lock();
                const has = self.queue_head < self.queue.items.len;
                self.participant.mutex.unlock();
                if (has) return true;
            }
            if (!infinite and types.monotonicNanos() >= deadline) return false;

            const wait_ms: i32 = if (infinite)
                1000
            else
                @intCast(@max(1, @divTrunc(deadline - types.monotonicNanos(), std.time.ns_per_ms)));
            var fds: [3]std.posix.pollfd = undefined;
            var count: usize = 0;
            if (app_poll) {
                if (self.participant.user_uc.fd >= 0) {
                    fds[count] = .{ .fd = self.participant.user_uc.fd, .events = std.posix.POLL.IN, .revents = 0 };
                    count += 1;
                }
                if (self.participant.user_uc6.fd >= 0) {
                    fds[count] = .{ .fd = self.participant.user_uc6.fd, .events = std.posix.POLL.IN, .revents = 0 };
                    count += 1;
                }
            }
            if (self.data_fd >= 0) {
                fds[count] = .{ .fd = self.data_fd, .events = std.posix.POLL.IN, .revents = 0 };
                count += 1;
            }
            if (count == 0) {
                _ = std.os.linux.nanosleep(&std.os.linux.timespec{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
                continue;
            }
            const ready = std.posix.poll(fds[0..count], wait_ms) catch return false;
            if (ready <= 0) continue;
            var user_ready = false;
            for (fds[0..count]) |fd| {
                if ((fd.revents & std.posix.POLL.IN) == 0) continue;
                if (fd.fd == self.data_fd) {
                    var counter: u64 = 0;
                    _ = std.posix.read(self.data_fd, std.mem.asBytes(&counter)) catch {};
                } else {
                    user_ready = true;
                }
            }
            if (user_ready) _ = self.participant.pollUserData();
        }
    }

    /// Block until every matched durable writer replayed its history and all
    /// advertised samples were received, or the timeout expires.
    pub fn waitForHistoricalData(self: *LocalReader, timeout_ms: i32) bool {
        const infinite = timeout_ms < 0;
        const deadline = types.monotonicNanos() + @as(i64, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            self.participant.mutex.lock();
            var pending = false;
            for (self.matched.items) |matched| {
                if (!matched.durable) continue;
                const endpoint = self.participant.remote_endpoints.getPtr(matched.guid) orelse continue;
                const rx = endpoint.rx;
                if (rx == null or !rx.?.heartbeat_seen or rx.?.base <= rx.?.highest) {
                    pending = true;
                    break;
                }
            }
            self.participant.mutex.unlock();
            if (!pending) return true;
            if (!infinite and types.monotonicNanos() >= deadline) return false;

            const wait_ms: i32 = if (infinite)
                10
            else blk: {
                const remaining = deadline - types.monotonicNanos();
                if (remaining <= 0) return false;
                break :blk @intCast(@min(@as(i64, 10), @max(@as(i64, 1), @divTrunc(remaining, std.time.ns_per_ms))));
            };
            if (self.data_fd >= 0) {
                var fds = [_]std.posix.pollfd{.{ .fd = self.data_fd, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.posix.poll(&fds, wait_ms) catch return false;
                if ((fds[0].revents & std.posix.POLL.IN) != 0) {
                    var counter: u64 = 0;
                    _ = std.posix.read(self.data_fd, std.mem.asBytes(&counter)) catch {};
                }
            } else {
                _ = std.os.linux.nanosleep(&std.os.linux.timespec{ .sec = 0, .nsec = @as(i64, wait_ms) * std.time.ns_per_ms }, null);
            }
        }
    }

    pub fn livelinessChangedCount(self: *LocalReader) u64 {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.liveliness_changed;
    }

    pub fn deadlineMissedCount(self: *LocalReader) u64 {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.deadline_missed;
    }

    pub const DrainStats = struct {
        count: usize,
        last_seq: u32,
        lost: u64,
        /// Samples that arrived after a higher sequence number (retransmission
        /// fills or duplicate deliveries).
        late: u64 = 0,
    };

    /// Drain queued samples and derive sequence-number loss without copying
    /// payloads. `seq_offset` locates a little-endian u32 sequence number in
    /// each payload (benchmark convention; 0 for raw payloads, 4 when a CDR
    /// encapsulation header precedes it).
    pub fn drainSeqStats(self: *LocalReader, gpa: std.mem.Allocator, seq_offset: usize) DrainStats {
        _ = gpa;
        if (!self.queue_nonempty.load(.acquire)) {
            return .{ .count = 0, .last_seq = 0, .lost = 0 };
        }
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        var stats = DrainStats{ .count = 0, .last_seq = 0, .lost = 0 };
        for (self.queue.items[self.queue_head..]) |entry| {
            stats.count += 1;
            if (entry.len >= seq_offset and entry.len - seq_offset >= 4) {
                const payload = self.entryPayload(entry);
                const seq = std.mem.readInt(u32, payload[seq_offset..][0..4], .little);
                if (!self.bench_have_seq) {
                    self.bench_have_seq = true;
                    self.bench_expected_seq = seq +% 1;
                } else if (seq >= self.bench_expected_seq) {
                    stats.lost += seq - self.bench_expected_seq;
                    self.bench_expected_seq = seq +% 1;
                } else {
                    stats.late += 1;
                }
                stats.last_seq = @max(stats.last_seq, seq);
            }
        }
        self.clearQueueLocked();
        self.publishQueueStateLocked();
        return stats;
    }

    pub fn matchedCount(self: *LocalReader) usize {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.matched.items.len;
    }

    pub fn topic(self: *const LocalReader) []const u8 {
        return self.topic_name;
    }

    /// Reclaim dead payload bytes. Must be called with the participant lock
    /// held.
    pub fn compactLocked(self: *LocalReader) void {
        if (self.queue_head == 0) return;
        if (self.queue_head >= self.queue.items.len) {
            self.clearQueueLocked();
            return;
        }
        const result = @import("reader/compaction.zig").relocate(self.queue.items, self.arena.items, self.queue_head);
        self.arena.items.len = result.bytes;
        self.queue.items.len = result.entries;
        self.queue_head = 0;
        self.publishQueueStateLocked();
    }

    /// Compact only when a substantial consumed prefix can be reclaimed.
    /// A large live arena alone is not a reason to move it on every enqueue.
    /// The participant lock must be held.
    pub fn maybeCompactLocked(self: *LocalReader) void {
        if (@import("reader/compaction.zig").needed(self.queue.items, self.queue_head, self.arena.items.len)) self.compactLocked();
    }

    pub fn instanceState(self: *LocalReader, key_hash: [16]u8) ?InstanceState {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.instances.get(key_hash);
    }

    /// Copy the GUIDs of the remote writers matched to this reader.
    pub fn matchedPublicationGuids(self: *LocalReader, gpa: std.mem.Allocator) ![]types.Guid {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        const out = try gpa.alloc(types.Guid, self.matched.items.len);
        for (self.matched.items, 0..) |entry, i| out[i] = entry.guid;
        return out;
    }

    /// True when the remote writer GUID is in this reader's match set.
    pub fn hasMatchedWriter(self: *LocalReader, guid: types.Guid) bool {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        for (self.matched.items) |entry| {
            if (entry.guid.eql(guid)) return true;
        }
        return false;
    }

    /// Install a type-aware key extractor. It is called once for each new
    /// keyed instance to cache the serialized key for `getKeyValue`.
    pub fn setKeyExtractor(
        self: *LocalReader,
        context: ?*anyopaque,
        extractor: ?*const fn (context: ?*anyopaque, payload: []const u8, out: *std.ArrayList(u8), gpa: std.mem.Allocator) bool,
    ) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.key_context = context;
        self.key_extractor = extractor;
    }

    /// Serialized key cached for an instance handle, if any. The caller must
    /// hold the participant mutex; the slice stays valid until the reader is
    /// destroyed.
    pub fn cachedKeyLocked(self: *LocalReader, handle: [16]u8) ?[]const u8 {
        return self.instance_keys.get(handle);
    }

    fn acquireLoanStorage(self: *LocalReader) ?*LoanStorage {
        var used = self.loan_storage_used.load(.acquire);
        while (true) {
            const free = ~used;
            if (free == 0) return null;
            const bit = free & (~free +% 1);
            if (self.loan_storage_used.cmpxchgWeak(used, used | bit, .acq_rel, .acquire) == null) {
                return &self.loan_storage[@ctz(bit)];
            }
            used = self.loan_storage_used.load(.acquire);
        }
    }

    fn releaseLoanStorage(self: *LocalReader, storage: *LoanStorage) void {
        const base = @intFromPtr(&self.loan_storage);
        const index = (@intFromPtr(storage) - base) / @sizeOf(LoanStorage);
        _ = self.loan_storage_used.fetchAnd(~(@as(u8, 1) << @intCast(index)), .release);
    }

    pub fn deinit(self: *LocalReader, gpa: std.mem.Allocator) void {
        self.participant.mutex.lock();
        for (self.queue.items) |*entry| {
            if (entry.owned) |buf| gpa.free(buf);
            if (entry.ipc) |slot| {
                self.releaseIpcSampleLocked(slot);
                entry.ipc = null;
            }
        }
        self.participant.mutex.unlock();
        self.queue.deinit(gpa);
        self.arena.deinit(gpa);
        self.coherent.deinit(gpa);
        self.coercion_cache.deinit(gpa);
        self.owned_data_tags.deinit(gpa);
        self.content_filter_owned.deinit(gpa);
        self.ordered.deinit(gpa);
        self.matched.deinit(gpa);
        self.incompatible.deinit(gpa);
        self.instances.deinit(gpa);
        self.instance_generation.deinit(gpa);
        self.instance_state_since.deinit(gpa);
        self.instance_disposed_generations.deinit(gpa);
        self.instance_no_writers_generations.deinit(gpa);
        self.instance_counts.deinit(gpa);
        self.instance_owner.deinit(gpa);
        self.instance_last_delivery_ns.deinit(gpa);
        self.instance_last_source.deinit(gpa);
        self.instance_last_receive_ns.deinit(gpa);
        self.instance_deadline_event_ns.deinit(gpa);
        var key_it = self.instance_keys.valueIterator();
        while (key_it.next()) |bytes| gpa.free(bytes.*);
        self.instance_keys.deinit(gpa);
        if (self.data_fd >= 0) _ = std.os.linux.close(self.data_fd);
        gpa.free(self.topic_name);
        gpa.free(self.type_name);
        if (self.partition.len != 0) gpa.free(self.partition);
        if (self.type_information.len != 0) gpa.free(self.type_information);
        gpa.destroy(self);
    }
};

/// One sample borrowed through `takeLoan`. The payload points into the
/// reader arena and stays valid until the owning `Loan` is returned.
pub const LoanedSample = struct {
    sn: types.SequenceNumber,
    writer_guid: types.Guid,
    payload: []const u8,
    valid: bool = true,
    instance_state: InstanceState = .alive,
    key_hash: ?[16]u8 = null,
    timestamp: types.Timestamp = .{},
    sample_state: SampleState = .not_read,
    view_state: ViewState = .new,
    instance_handle: [16]u8 = [_]u8{0} ** 16,
    disposed_generation_count: u32 = 0,
    no_writers_generation_count: u32 = 0,
    sample_rank: u32 = 0,
    instance_rank: u32 = 0,
    generation_rank: i32 = 0,
    absolute_generation_rank: i32 = 0,
    sample_identity: types.SampleIdentity = .{},
    related_sample_identity: types.SampleIdentity = .{},

    pub fn info(self: LoanedSample) SampleInfo {
        return .{
            .sample_state = self.sample_state,
            .view_state = self.view_state,
            .instance_state = self.instance_state,
            .instance_handle = self.instance_handle,
            .disposed_generation_count = self.disposed_generation_count,
            .no_writers_generation_count = self.no_writers_generation_count,
            .sample_rank = self.sample_rank,
            .instance_rank = self.instance_rank,
            .generation_rank = self.generation_rank,
            .absolute_generation_rank = self.absolute_generation_rank,
            .timestamp = self.timestamp,
            .valid = self.valid,
            .writer_guid = self.writer_guid,
            .sample_identity = self.sample_identity,
            .related_sample_identity = self.related_sample_identity,
        };
    }
};

/// A batch of samples borrowed from a reader. Release it with `deinit` (or
/// `LocalReader.returnLoan`) before dropping the reader.
/// Recycled storage for a one-sample loan: the latency path would otherwise
/// allocate and free two small arrays per take.
pub const LoanStorage = struct {
    samples: [1]LoanedSample = undefined,
    ipc: [1]?*IpcHolder = undefined,
};

pub const Loan = struct {
    reader: *LocalReader,
    samples: []LoanedSample = &.{},
    /// Recycled single-sample storage; the arrays must not be freed when set.
    storage: ?*LoanStorage = null,
    /// Arena detached from the reader while the loan is outstanding.
    arena: std.ArrayListUnmanaged(u8) = .empty,
    /// Shared-memory block references backing zero-copy loan samples. They
    /// stay alive until `returnLoan` (or `Loan.deinit`).
    ipc_held: []?*IpcHolder = &.{},
    /// Built by the single-threaded unlocked take path: the participant
    /// mutex was not held while the reader queue was inspected.
    unlocked: bool = false,

    pub fn deinit(self: *Loan, gpa: std.mem.Allocator) void {
        self.reader.returnLoan(self, gpa);
    }
};

test {
    _ = @import("reader/ranks.zig");
    _ = @import("reader/compaction.zig");
}
