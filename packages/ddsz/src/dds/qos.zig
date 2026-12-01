//! DDS QoS policies used by endpoint discovery and matching.

const std = @import("std");
const types = @import("../rtps/types.zig");
const data_tags = @import("data_tags.zig");
const property = @import("property.zig");

pub const ReliabilityKind = enum(u32) {
    best_effort = 1,
    reliable = 2,
};

pub const DurabilityKind = enum(u32) {
    volatile_ = 0,
    transient_local = 1,
    transient = 2,
    persistent = 3,
};

pub const HistoryKind = enum(u32) {
    keep_last = 0,
    keep_all = 1,
};

pub const OwnershipKind = enum(u32) {
    shared = 0,
    exclusive = 1,
};

pub const DestinationOrderKind = enum(u32) {
    reception = 0,
    source = 1,
};

pub const PresentationScope = enum(u32) {
    instance = 0,
    topic = 1,
    group = 2,
};

pub const Presentation = struct {
    access_scope: PresentationScope = .instance,
    coherent_access: bool = false,
    ordered_access: bool = false,
};

pub const LivelinessKind = enum(u32) {
    automatic = 0,
    manual_by_participant = 1,
    manual_by_topic = 2,
};

pub const Reliability = struct {
    kind: ReliabilityKind = .reliable,
    max_blocking_time: types.Duration = types.Duration.fromMillis(100),
};

pub const Durability = struct {
    kind: DurabilityKind = .volatile_,
};

pub const History = struct {
    kind: HistoryKind = .keep_last,
    depth: i32 = 1,
};

pub const ResourceLimits = struct {
    max_samples: u32 = 5000,
    max_instances: u32 = 10,
    max_samples_per_instance: u32 = 400,
};

pub const DurabilityService = struct {
    /// False keeps the policy absent from discovery and replay.
    enabled: bool = false,
    cleanup_delay: types.Duration = .{},
    history: History = .{},
    max_samples: u32 = 5000,
    max_instances: u32 = 10,
    max_samples_per_instance: u32 = 400,
};

pub const Liveliness = struct {
    kind: LivelinessKind = .automatic,
    lease_duration: types.Duration = types.Duration.infinite,
};

pub const WriterDataLifecycle = struct {
    autodispose_unregistered_instances: bool = true,
};

pub const ReaderDataLifecycle = struct {
    autopurge_nowriter_samples_delay: types.Duration = types.Duration.infinite,
    autopurge_disposed_samples_delay: types.Duration = types.Duration.infinite,
};

/// FastDDS PublishModeQosPolicy. A local (non-wire) policy selecting how the
/// writer hands samples to the transport:
/// - `synchronous` writes in the calling thread before returning.
/// - `asynchronous` queues the sample and returns immediately; the event
///   thread performs the transport write.
/// - `adaptive` (ddsz default) sends an idle writer's sample synchronously
///   and coalesces bursts on the event thread.
/// FastDDS's C++ enum uses the `*_PUBLISH_MODE` names while its XML profiles
/// use `SYNCHRONOUS`/`ASYNCHRONOUS`; both spellings are accepted.
pub const PublishMode = enum(u32) { adaptive = 0, synchronous = 1, asynchronous = 2 };

pub const WriterQos = struct {
    reliability: Reliability = .{},
    durability: Durability = .{},
    history: History = .{},
    resource_limits: ResourceLimits = .{},
    durability_service: DurabilityService = .{},
    ownership: OwnershipKind = .shared,
    ownership_strength: i32 = 0,
    destination_order: DestinationOrderKind = .reception,
    liveliness: Liveliness = .{},
    writer_data_lifecycle: WriterDataLifecycle = .{},
    deadline: types.Duration = types.Duration.infinite,
    latency_budget: types.Duration = .{},
    lifespan: types.Duration = types.Duration.infinite,
    time_based_filter: types.Duration = .{},
    data_representation: u16 = 0, // XCDR1
    /// RTPS 2.4 / FastDDS DisablePositiveACKsQosPolicy. Both endpoints must
    /// enable it; the writer then does not expect positive ACKs and the reader
    /// only reports gaps.
    disable_positive_acks: bool = false,
    /// Single partition name. "" is the default partition; "*" matches any.
    partition: []const u8 = "",
    presentation: Presentation = .{},
    user_data: []const u8 = "",
    topic_data: []const u8 = "",
    group_data: []const u8 = "",
    /// DDS TransportPriorityQosPolicy. Advertised in SEDP as a transport
    /// hint; ddsz shares one participant socket, so it does not change
    /// per-sample scheduling.
    transport_priority: i32 = 0,
    /// DDS PropertyQosPolicy (propagated through SPDP/SEDP).
    properties: property.Set = .{},
    /// DDS-Security DataTagQosPolicy. Immutable after endpoint creation.
    data_tags: []const data_tags.Tag = &.{},
    /// FastDDS PublishModeQosPolicy (local policy, not advertised in SEDP).
    publish_mode: PublishMode = .adaptive,

    pub fn isReliable(self: WriterQos) bool {
        return self.reliability.kind == .reliable;
    }
};

/// DDS-XTypes TypeConsistencyEnforcementQosPolicy. Defaults follow the
/// XTypes 1.3 specification and match FastDDS/CycloneDDS: coercion is allowed
/// and string/sequence bounds are ignored unless the reader opts in.
pub const TypeConsistency = struct {
    kind: Kind = .allow_type_coercion,
    ignore_sequence_bounds: bool = true,
    ignore_string_bounds: bool = true,
    ignore_member_names: bool = false,
    prevent_type_widening: bool = false,
    force_type_validation: bool = false,

    pub const Kind = enum(u16) { disallow_type_coercion = 0, allow_type_coercion = 1 };

    /// Effective values after the DISALLOW_TYPE_COERCION overrides
    /// (XTypes 1.3 §7.6.3.4.1).
    pub fn effective(self: TypeConsistency) TypeConsistency {
        if (self.kind == .allow_type_coercion) return self;
        return .{
            .kind = .disallow_type_coercion,
            .ignore_sequence_bounds = false,
            .ignore_string_bounds = false,
            .ignore_member_names = false,
            .prevent_type_widening = true,
            .force_type_validation = self.force_type_validation,
        };
    }
};

pub const ReaderQos = struct {
    reliability: Reliability = .{},
    durability: Durability = .{},
    history: History = .{},
    resource_limits: ResourceLimits = .{},
    durability_service: DurabilityService = .{},
    ownership: OwnershipKind = .shared,
    destination_order: DestinationOrderKind = .reception,
    liveliness: Liveliness = .{},
    reader_data_lifecycle: ReaderDataLifecycle = .{},
    deadline: types.Duration = types.Duration.infinite,
    latency_budget: types.Duration = .{},
    time_based_filter: types.Duration = .{},
    data_representation: u16 = 0, // XCDR1
    type_consistency: TypeConsistency = .{},
    /// RTPS 2.4 / FastDDS DisablePositiveACKsQosPolicy. When set, this reader
    /// only sends ACKNACKs for gaps and never acknowledges received samples.
    disable_positive_acks: bool = false,
    partition: []const u8 = "",
    presentation: Presentation = .{},
    user_data: []const u8 = "",
    topic_data: []const u8 = "",
    group_data: []const u8 = "",
    /// DDS PropertyQosPolicy (propagated through SEDP).
    properties: property.Set = .{},
    /// DDS-Security DataTagQosPolicy. Immutable after endpoint creation.
    data_tags: []const data_tags.Tag = &.{},

    pub fn isReliable(self: ReaderQos) bool {
        return self.reliability.kind == .reliable;
    }
};

/// DDS partition matching. Partition lists are stored as comma-separated
/// names; an empty list is the default partition and `*` matches any name.
/// A match requires at least one name pair to be equal or to contain `*`.
pub fn partitionsMatch(writer: []const u8, reader: []const u8) bool {
    if (writer.len == 0 and reader.len == 0) return true;
    var writer_it = std.mem.splitScalar(u8, writer, ',');
    while (writer_it.next()) |writer_name| {
        if (writer_name.len == 0) continue;
        if (std.mem.eql(u8, writer_name, "*")) return true;
        var reader_it = std.mem.splitScalar(u8, reader, ',');
        while (reader_it.next()) |reader_name| {
            if (reader_name.len == 0) continue;
            if (std.mem.eql(u8, reader_name, "*")) return true;
            if (std.mem.eql(u8, writer_name, reader_name)) return true;
        }
    }
    return false;
}

/// DDS QosPolicyId_t values for the policies this implementation matches on.
pub const policy_id = struct {
    pub const presentation: u32 = 3;
    pub const durability: u32 = 2;
    pub const deadline: u32 = 4;
    pub const latency_budget: u32 = 5;
    pub const ownership: u32 = 6;
    pub const liveliness: u32 = 8;
    pub const partition: u32 = 10;
    pub const reliability: u32 = 11;
    pub const destination_order: u32 = 12;
    pub const disable_positive_acks: u32 = 25;
};

/// Return the policy that prevents the writer from satisfying the reader, or
/// null when the endpoints are compatible.
pub fn firstIncompatibility(writer: WriterQos, reader: ReaderQos) ?u32 {
    if (reader.reliability.kind == .reliable and writer.reliability.kind == .best_effort) return policy_id.reliability;
    if (@intFromEnum(reader.durability.kind) > @intFromEnum(writer.durability.kind)) return policy_id.durability;
    if (@intFromEnum(reader.presentation.access_scope) > @intFromEnum(writer.presentation.access_scope)) return policy_id.presentation;
    if (reader.presentation.coherent_access and !writer.presentation.coherent_access) return policy_id.presentation;
    if (reader.presentation.ordered_access and !writer.presentation.ordered_access) return policy_id.presentation;
    if (writer.deadline.toNanos() > reader.deadline.toNanos()) return policy_id.deadline;
    if (writer.latency_budget.toNanos() > reader.latency_budget.toNanos()) return policy_id.latency_budget;
    if (writer.ownership != reader.ownership) return policy_id.ownership;
    if (@intFromEnum(writer.liveliness.kind) < @intFromEnum(reader.liveliness.kind)) return policy_id.liveliness;
    if (writer.liveliness.lease_duration.toNanos() > reader.liveliness.lease_duration.toNanos()) return policy_id.liveliness;
    if (@intFromEnum(writer.destination_order) < @intFromEnum(reader.destination_order)) return policy_id.destination_order;
    if (writer.reliability.kind == .reliable and reader.reliability.kind == .reliable and
        writer.disable_positive_acks != reader.disable_positive_acks)
    {
        return policy_id.disable_positive_acks;
    }
    if (!partitionsMatch(writer.partition, reader.partition)) return policy_id.partition;
    return null;
}

pub fn writersMatch(writer: WriterQos, reader: ReaderQos) bool {
    return firstIncompatibility(writer, reader) == null;
}

test "incompatible QoS reports the first blocking policy" {
    var writer = WriterQos{};
    var reader = ReaderQos{};
    try std.testing.expect(firstIncompatibility(writer, reader) == null);

    writer.reliability.kind = .best_effort;
    reader.reliability.kind = .reliable;
    try std.testing.expectEqual(policy_id.reliability, firstIncompatibility(writer, reader).?);

    reader.reliability.kind = .best_effort;
    writer.partition = "alpha";
    reader.partition = "beta";
    try std.testing.expectEqual(policy_id.partition, firstIncompatibility(writer, reader).?);

    reader.partition = "alpha";
    try std.testing.expect(firstIncompatibility(writer, reader) == null);
}

test "disable positive acks requires matching reliable endpoints" {
    var writer = WriterQos{};
    var reader = ReaderQos{};
    try std.testing.expect(writersMatch(writer, reader));

    reader.disable_positive_acks = true;
    try std.testing.expectEqual(policy_id.disable_positive_acks, firstIncompatibility(writer, reader).?);

    writer.disable_positive_acks = true;
    try std.testing.expect(writersMatch(writer, reader));

    // The policy only constrains reliable traffic.
    writer.reliability.kind = .best_effort;
    reader.reliability.kind = .best_effort;
    reader.disable_positive_acks = false;
    try std.testing.expect(writersMatch(writer, reader));
}

test "presentation QoS compatibility" {
    var writer = WriterQos{};
    var reader = ReaderQos{};
    reader.presentation.access_scope = .topic;
    try std.testing.expectEqual(policy_id.presentation, firstIncompatibility(writer, reader).?);

    writer.presentation.access_scope = .group;
    try std.testing.expect(firstIncompatibility(writer, reader) == null);

    reader.presentation.coherent_access = true;
    try std.testing.expectEqual(policy_id.presentation, firstIncompatibility(writer, reader).?);
    writer.presentation.coherent_access = true;
    try std.testing.expect(firstIncompatibility(writer, reader) == null);

    reader.presentation.ordered_access = true;
    try std.testing.expectEqual(policy_id.presentation, firstIncompatibility(writer, reader).?);
    writer.presentation.ordered_access = true;
    try std.testing.expect(firstIncompatibility(writer, reader) == null);
}

test "QoS matching rules" {
    var writer = WriterQos{};
    var reader = ReaderQos{};
    try std.testing.expect(writersMatch(writer, reader));

    writer.reliability.kind = .best_effort;
    reader.reliability.kind = .reliable;
    try std.testing.expect(!writersMatch(writer, reader));

    reader.reliability.kind = .best_effort;
    try std.testing.expect(writersMatch(writer, reader));

    writer.reliability.kind = .reliable;
    writer.durability.kind = .transient_local;
    reader.durability.kind = .transient_local;
    try std.testing.expect(writersMatch(writer, reader));

    reader.durability.kind = .persistent;
    try std.testing.expect(!writersMatch(writer, reader));

    writer.durability.kind = .volatile_;
    reader.durability.kind = .volatile_;
    writer.partition = "alpha";
    reader.partition = "beta";
    try std.testing.expect(!writersMatch(writer, reader));
    reader.partition = "alpha";
    try std.testing.expect(writersMatch(writer, reader));
    reader.partition = "*";
    try std.testing.expect(writersMatch(writer, reader));

    // Multi-name partition lists match on any pair.
    writer.partition = "alpha,gamma";
    reader.partition = "beta,gamma";
    try std.testing.expect(writersMatch(writer, reader));
    reader.partition = "beta,delta";
    try std.testing.expect(!writersMatch(writer, reader));
    reader.partition = "beta,*";
    try std.testing.expect(writersMatch(writer, reader));
    writer.partition = "";
    reader.partition = "alpha";
    try std.testing.expect(!writersMatch(writer, reader));
    reader.partition = "";
    try std.testing.expect(writersMatch(writer, reader));

    writer.ownership = .exclusive;
    reader.ownership = .shared;
    try std.testing.expect(!writersMatch(writer, reader));
    reader.ownership = .exclusive;
    try std.testing.expect(writersMatch(writer, reader));
}

test "liveliness, latency budget and destination order matching" {
    var writer = WriterQos{};
    var reader = ReaderQos{};
    try std.testing.expect(writersMatch(writer, reader));

    writer.latency_budget = types.Duration.fromMillis(20);
    reader.latency_budget = types.Duration.fromMillis(10);
    try std.testing.expectEqual(policy_id.latency_budget, firstIncompatibility(writer, reader).?);
    reader.latency_budget = types.Duration.fromMillis(20);
    try std.testing.expect(writersMatch(writer, reader));

    writer.liveliness.kind = .automatic;
    reader.liveliness.kind = .manual_by_participant;
    try std.testing.expectEqual(policy_id.liveliness, firstIncompatibility(writer, reader).?);
    writer.liveliness.kind = .manual_by_topic;
    try std.testing.expect(writersMatch(writer, reader));
    writer.liveliness.lease_duration = types.Duration.fromMillis(500);
    reader.liveliness.lease_duration = types.Duration.fromMillis(100);
    try std.testing.expectEqual(policy_id.liveliness, firstIncompatibility(writer, reader).?);
    reader.liveliness.lease_duration = types.Duration.fromMillis(500);
    try std.testing.expect(writersMatch(writer, reader));

    writer.destination_order = .reception;
    reader.destination_order = .source;
    try std.testing.expectEqual(policy_id.destination_order, firstIncompatibility(writer, reader).?);
    writer.destination_order = .source;
    try std.testing.expect(writersMatch(writer, reader));
}
