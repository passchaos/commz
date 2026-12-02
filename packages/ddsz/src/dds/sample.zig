//! DDS sample value types shared by the reader queue and the receive pipeline.

const std = @import("std");
const ipc = @import("ipc");
const types = @import("../rtps/types.zig");

/// Sentinel for `Sample.history_chunk`: the payload was allocated on its own
/// (persistence replay, control markers) rather than from a history chunk.
pub const no_history_chunk: u32 = std.math.maxInt(u32);

pub const Sample = struct {
    sn: types.SequenceNumber,
    payload: []u8,
    inline_qos: ?[]u8 = null,
    key: bool = false,
    timestamp_ns: i64 = 0,
    timestamp: types.Timestamp = .{},
    /// Index of the owning writer's history chunk holding `payload`, or
    /// `no_history_chunk` when the payload is an independent allocation.
    history_chunk: u32 = no_history_chunk,
    /// The payload (and inline QoS) were released after every matched
    /// reliable reader acknowledged the sample. The history entry remains for
    /// resource accounting, but the sample can no longer be repaired.
    payload_released: bool = false,
};

/// Optional per-write parameters. `related_sample_identity` is the RTPS
/// sample identity being replied to (DDS-RPC request/reply correlation).
pub const WriteParams = struct {
    source_timestamp: ?types.Timestamp = null,
    related_sample_identity: ?types.SampleIdentity = null,
};

pub const InstanceState = enum(u8) {
    alive = 0,
    disposed = 1,
    unregistered = 2,
};

/// DDS sample state values (DDS_SampleStateKind).
pub const SampleState = enum(u8) {
    read = 0x01,
    not_read = 0x02,
};

/// DDS view state values (DDS_ViewStateKind).
pub const ViewState = enum(u8) {
    new = 0x01,
    not_new = 0x02,
};

pub const ReceivedSample = struct {
    sn: types.SequenceNumber,
    writer_guid: types.Guid,
    payload: []u8,
    valid: bool = true,
    instance_state: InstanceState = .alive,
    key_hash: ?[16]u8 = null,
    timestamp: types.Timestamp = .{},
    /// DDS SampleInfo: read/not-read state at take time.
    sample_state: SampleState = .not_read,
    /// DDS SampleInfo: new/not-new view state at take time.
    view_state: ViewState = .new,
    /// DDS SampleInfo: 16-byte key hash of the instance (zero when keyless).
    instance_handle: [16]u8 = [_]u8{0} ** 16,
    /// DDS SampleInfo: times this instance has been disposed.
    disposed_generation_count: u32 = 0,
    /// DDS SampleInfo: times this instance has lost all writers.
    no_writers_generation_count: u32 = 0,
    /// Number of queued samples of the same instance that follow this one.
    sample_rank: u32 = 0,
    /// Number of other instances that have queued samples after this one.
    instance_rank: u32 = 0,
    generation_rank: i32 = 0,
    absolute_generation_rank: i32 = 0,
    /// Identity of this sample: writer GUID plus sequence number.
    sample_identity: types.SampleIdentity = .{},
    /// Identity this sample replies to, when the writer supplied one.
    related_sample_identity: types.SampleIdentity = .{},

    /// Copy the DDS SampleInfo portion of this sample.
    pub fn info(self: ReceivedSample) SampleInfo {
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

/// DDS SampleInfo metadata for a sample returned by a read or take call.
pub const SampleInfo = struct {
    sample_state: SampleState = .not_read,
    view_state: ViewState = .new,
    instance_state: InstanceState = .alive,
    instance_handle: [16]u8 = [_]u8{0} ** 16,
    disposed_generation_count: u32 = 0,
    no_writers_generation_count: u32 = 0,
    sample_rank: u32 = 0,
    instance_rank: u32 = 0,
    generation_rank: i32 = 0,
    absolute_generation_rank: i32 = 0,
    /// Source timestamp carried by the sample.
    timestamp: types.Timestamp = .{},
    /// False for dispose/unregister control samples.
    valid: bool = true,
    /// Writer that produced the sample.
    writer_guid: types.Guid = .{},
    /// Identity of this sample: writer GUID plus sequence number.
    sample_identity: types.SampleIdentity = .{},
    /// Identity this sample replies to. Unknown when the sample does not
    /// carry `PID_RELATED_SAMPLE_IDENTITY`.
    related_sample_identity: types.SampleIdentity = .{},
};

pub const QueuedSample = struct {
    offset: usize,
    len: usize,
    sn: types.SequenceNumber,
    writer_guid: types.Guid,
    valid: bool = true,
    instance_state: InstanceState = .alive,
    key_hash: ?[16]u8 = null,
    timestamp: types.Timestamp = .{},
    /// DDS sample state: set by `read`, cleared when the sample is taken.
    read: bool = false,
    /// DDS view state: first sample of a new instance generation.
    view_new: bool = false,
    /// Instance generation this sample belongs to (0 for the first).
    generation: u32 = 0,
    /// DDS disposed/no-writers generation counts at enqueue time.
    disposed_generations: u32 = 0,
    no_writers_generations: u32 = 0,
    /// Related sample identity carried in inline QoS, if any.
    related_identity: ?types.SampleIdentity = null,
    /// Heap buffer owned by this queue entry instead of the reader arena.
    /// Reassembled large samples are handed over here so the receive path
    /// does not copy them into the arena a second time. `take` transfers
    /// ownership to the caller; clearing or dropping the entry recycles it.
    owned: ?[]u8 = null,
    /// Zero-copy shared-memory sample owned by this queue entry. `offset` and
    /// `len` select the DDS payload inside `ipc.payload`; dropping or taking
    /// the entry releases the block reference. The value lives in the
    /// reader's recycled slot pool so the queue entry stays small.
    ipc: ?*ipc.shm.topic.Received = null,
};

pub fn queuedSampleMatches(entry: QueuedSample, sample_states: u8, view_states: u8, instance_states: u8) bool {
    const sample_bit: u8 = if (entry.read) 0x01 else 0x02;
    if ((sample_states & sample_bit) == 0) return false;
    const view_bit: u8 = if (entry.view_new) 0x01 else 0x02;
    if ((view_states & view_bit) == 0) return false;
    const instance_bit: u8 = switch (entry.instance_state) {
        .alive => 0x01,
        .disposed => 0x02,
        .unregistered => 0x04,
    };
    return (instance_states & instance_bit) != 0;
}
