//! DDS status kinds and per-entity status snapshots.
//!
//! Statuses are accumulated by the participant and exposed through
//! `LocalReader.readStatus` / `LocalWriter.readStatus`. Reading a status
//! clears its pending bit and resets the change counters, which is what makes
//! `StatusCondition` edge-triggered like the DDS specification requires.

const std = @import("std");

pub const StatusKind = enum(u5) {
    publication_matched = 0,
    subscription_matched = 1,
    offered_deadline_missed = 2,
    requested_deadline_missed = 3,
    liveliness_changed = 4,
    sample_rejected = 5,
    sample_lost = 6,
    offered_incompatible_qos = 7,
    requested_incompatible_qos = 8,
    liveliness_lost = 9,
    inconsistent_topic = 10,
};

/// Mask with every implemented status enabled.
pub const all_mask: u32 = (@as(u32, 1) << (@intFromEnum(StatusKind.liveliness_lost) + 1)) - 1;

pub fn bit(kind: StatusKind) u32 {
    return @as(u32, 1) << @intFromEnum(kind);
}

pub const MatchedStatus = struct {
    total_count: u64 = 0,
    total_count_change: u64 = 0,
    current_count: u64 = 0,
    current_count_change: i64 = 0,
    /// Instance handle of the endpoint that matched or unmatched last
    /// (DDS `last_subscription_handle` / `last_publication_handle`).
    last_handle: [16]u8 = [_]u8{0} ** 16,
};

/// DDS INCONSISTENT_TOPIC status.
pub const InconsistentTopicStatus = struct {
    total_count: u64 = 0,
    total_count_change: u64 = 0,
};

pub const CountStatus = struct {
    total_count: u64 = 0,
    total_count_change: u64 = 0,
};

/// DDS Offered/RequestedDeadlineMissedStatus: counts plus the instance that
/// missed its deadline most recently.
pub const DeadlineMissedStatus = struct {
    total_count: u64 = 0,
    total_count_change: u64 = 0,
    last_instance_handle: [16]u8 = [_]u8{0} ** 16,
};

pub const IncompatibleQosStatus = struct {
    total_count: u64 = 0,
    total_count_change: u64 = 0,
    /// QosPolicyId_t of the most recently rejected endpoint.
    last_policy_id: u32 = 0,
};

/// DDS `SampleRejectedStatusKind`.
pub const SampleRejectedReason = enum(u32) {
    not_rejected = 0,
    rejected_by_instances_limit = 1,
    rejected_by_samples_limit = 2,
    rejected_by_samples_per_instance_limit = 3,
};

pub const SampleRejectedStatus = struct {
    total_count: u64 = 0,
    total_count_change: u64 = 0,
    last_reason: SampleRejectedReason = .not_rejected,
    last_instance_handle: [16]u8 = [_]u8{0} ** 16,
};

pub const LivelinessChangedStatus = struct {
    alive_count: u64 = 0,
    not_alive_count: u64 = 0,
    alive_count_change: i64 = 0,
    not_alive_count_change: i64 = 0,
};

pub const ReaderStatus = struct {
    subscription_matched: MatchedStatus = .{},
    requested_deadline_missed: DeadlineMissedStatus = .{},
    liveliness_changed: LivelinessChangedStatus = .{},
    sample_rejected: SampleRejectedStatus = .{},
    sample_lost: CountStatus = .{},
    requested_incompatible_qos: IncompatibleQosStatus = .{},
    /// Status bits that changed since the previous read.
    pending: u32 = 0,
};

pub const WriterStatus = struct {
    publication_matched: MatchedStatus = .{},
    offered_deadline_missed: DeadlineMissedStatus = .{},
    offered_incompatible_qos: IncompatibleQosStatus = .{},
    liveliness_lost: CountStatus = .{},
    /// Status bits that changed since the previous read.
    pending: u32 = 0,
};

/// DDS `DataReaderCacheStatus`: samples currently queued and the high-water
/// mark since the reader was created.
pub const DataReaderCacheStatus = struct {
    sample_count: u64 = 0,
    sample_count_peak: u64 = 0,
};

/// DDS `DataWriterCacheStatus`: samples currently retained in history and the
/// high-water mark.
pub const DataWriterCacheStatus = struct {
    sample_count: u64 = 0,
    sample_count_peak: u64 = 0,
};

test "status masks" {
    try std.testing.expectEqual(@as(u32, 1), bit(.publication_matched));
    try std.testing.expectEqual(@as(u32, 1 << 1), bit(.subscription_matched));
    try std.testing.expectEqual(@as(u32, 0x3ff), all_mask);
    try std.testing.expect((all_mask & bit(.sample_lost)) != 0);
}
