//! Discovered remote endpoint records and local match-set entries.

const std = @import("std");
const types = @import("../rtps/types.zig");
const sedp = @import("../discovery/sedp.zig");
const qos = @import("qos.zig");
const property = @import("property.zig");
const content_filter = @import("content_filter.zig");
const data_tags = @import("data_tags.zig");
const reliable_mod = @import("reliable.zig");
const security_endpoint = @import("security_endpoint.zig");
const participant_mod = @import("participant.zig");
const ipc_capability = @import("../local_ipc/capability.zig");

const ReliableRxState = reliable_mod.ReliableRxState;

pub const EndpointRecord = struct {
    /// In-process views borrow strings/type information from the endpoint.
    in_process: bool = false,
    /// Next local writer sequence, used for volatile in-process reader joins.
    local_next_sn: i64 = 1,
    guid: types.Guid,
    participant_guid: types.Guid,
    kind: sedp.EndpointKind,
    topic_name: []u8,
    type_name: []u8,
    partition: []u8 = &.{},
    user_data: []u8 = &.{},
    topic_data: []u8 = &.{},
    group_data: []u8 = &.{},
    /// Remote endpoint security attributes (PID_ENDPOINT_SECURITY_INFO).
    security_info: sedp.EndpointSecurityInfo = .{},
    has_security_info: bool = false,
    deadline: types.Duration = types.Duration.infinite,
    latency_budget: types.Duration = .{},
    lifespan: types.Duration = types.Duration.infinite,
    presentation: qos.Presentation = .{},
    durability_service: qos.DurabilityService = .{},
    data_representations: [4]u16 = undefined,
    data_representation_count: usize = 0,
    ownership: qos.OwnershipKind = .shared,
    ownership_strength: i32 = 0,
    transport_priority: i32 = 0,
    destination_order: qos.DestinationOrderKind = .reception,
    liveliness: qos.Liveliness = .{},
    /// Reliable receive window for this remote writer. Allocated on first
    /// traffic: remote readers never need it and best-effort writers only
    /// need it for GAP handling, so a domain with many discovered endpoints
    /// does not pay 8 KiB per record (the window dominated large-domain
    /// memory before it became lazy).
    rx: ?*ReliableRxState = null,
    /// Independent NACK_FRAG transmission serial for this writer proxy.
    nack_frag_count: i32 = 0,
    /// Serial committed under the control send lock, preserved on refresh.
    nack_frag_emitted: ?i32 = null,
    whole_feedback: @import("reader/sample_feedback_retry.zig").State = .{},
    /// Serialized XTypes TypeInformation (PID_TYPE_INFORMATION).
    type_information: []u8 = &.{},
    /// Minimal type id parsed from `type_information`.
    type_hash: ?[14]u8 = null,
    /// SCC length/index when the type is in a recursive component.
    type_scc_length: i32 = 0,
    type_scc_index: i32 = 0,
    reliability: qos.ReliabilityKind,
    durability: qos.DurabilityKind,
    history_depth: i32,
    unicast: ?types.Locator = null,
    unicast_v6: ?types.Locator = null,
    unicast_tcp: ?types.Locator = null,
    multicast: ?types.Locator = null,
    last_seen_ns: i64 = 0,
    /// Reader-side TypeConsistencyEnforcement policy advertised in SEDP.
    type_consistency: qos.TypeConsistency = .{},
    /// Remote reader suppresses positive ACKs (RTPS 2.4 / FastDDS).
    disable_positive_acks: bool = false,
    /// PropertyQosPolicy advertised by the remote endpoint.
    properties: property.Owned = .{},
    /// ContentFilterProperty advertised by a filtered remote reader.
    content_filter: content_filter.Owned = .{},
    /// DDS-Security data tags advertised by the remote endpoint.
    data_tags: data_tags.Owned = .{},
    /// Maximum serialized sample size including encapsulation, 0 when unknown.
    type_max_size: u32 = 0,
    /// Last time an ACKNACK was sent for this writer endpoint; DATA samples
    /// are batched, so acknowledging every submessage would cost one syscall
    /// per sample.
    last_ack_ns: i64 = 0,
    /// Base of the last NACK sent for this writer endpoint. A new gap base is
    /// reported immediately instead of waiting for the rate limit, so loss
    /// recovery does not have to wait for the next heartbeat.
    last_nack_base: i64 = 0,
    /// An ACKNACK is due but was deferred so the next outgoing DATA to the
    /// same peer can carry it instead of a separate packet.
    ack_deferred: bool = false,
    /// Deadline for a rate-limited positive ACKNACK that still has to be
    /// sent. The event loop wakes at this time instead of waiting for the
    /// next DATA or heartbeat from the writer.
    pending_ack_ns: i64 = 0,
    /// Local readers that match this remote writer. Rebuilt on endpoint or
    /// reader topology changes so the data path does not scan every reader
    /// and compare topic/type/QoS strings per sample.
    delivery_readers: []*participant_mod.LocalReader = &.{},
    delivery_storage: std.ArrayListUnmanaged(*participant_mod.LocalReader) = .empty,
    delivery_reliable: usize = 0,

    pub fn deinit(self: *EndpointRecord, gpa: std.mem.Allocator) void {
        if (self.delivery_storage.capacity != 0) {
            self.delivery_storage.deinit(gpa);
        } else if (self.delivery_readers.len != 0) {
            gpa.free(self.delivery_readers);
        }
        self.delivery_readers = &.{};
        self.delivery_storage = .empty;
        if (self.in_process) {
            if (self.rx) |state| gpa.destroy(state);
            return;
        }
        gpa.free(self.topic_name);
        gpa.free(self.type_name);
        if (self.partition.len != 0) gpa.free(self.partition);
        if (self.user_data.len != 0) gpa.free(self.user_data);
        if (self.topic_data.len != 0) gpa.free(self.topic_data);
        if (self.group_data.len != 0) gpa.free(self.group_data);
        if (self.type_information.len != 0) gpa.free(self.type_information);
        self.properties.deinit(gpa);
        self.content_filter.deinit(gpa);
        self.data_tags.deinit(gpa);
        if (self.rx) |state| gpa.destroy(state);
    }

    /// Allocate the reliable receive window on first use. The participant
    /// mutex must be held.
    pub fn ensureRx(self: *EndpointRecord, gpa: std.mem.Allocator) !*ReliableRxState {
        if (self.rx) |state| return state;
        const state = try gpa.create(ReliableRxState);
        state.* = .{ .reliable = self.reliability == .reliable };
        self.rx = state;
        return state;
    }
};

pub const MatchedReader = struct {
    in_process: bool = false,
    guid: types.Guid,
    locator: ?types.Locator,
    reliable: bool,
    ipc_capability: ?ipc_capability.Capability = null,
    /// The reader does not send positive ACKs; history backpressure and
    /// wait_for_acknowledgments must not wait on it.
    disable_positive_acks: bool = false,
    acked_through: i64 = 0,
    /// Join sequence for a reliable volatile reader. Its initial empty
    /// heartbeat baseline precedes a live-range advertisement until the
    /// first live sample is acknowledged.
    initial_heartbeat_sn: i64 = 0,
    history_sent: bool = false,
    /// Remote reader advertises DDS-Security payload/submessage protection.
    protected: bool = false,
    /// Writer crypto tokens have been sent to this reader.
    security_tokens_sent: bool = false,
    /// Number of token announcements sent (bounded retries until the remote
    /// endpoint is approved).
    security_token_attempts: u8 = 0,
    /// Last retransmission request served for this reader. ACKNACKs that
    /// repeat the same first missing sequence number within
    /// `RETRANSMIT_SUPPRESSION_NS` are treated as acknowledgments of the
    /// in-flight repair, not as a reason to resend the same batch again.
    last_nack_base: i64 = 0,
    last_nack_ns: i64 = 0,
    /// RTT estimate from unambiguous fragment repair acknowledgments.
    repair_timing: @import("writer/recovery.zig").Timing = .{},
};

pub const MatchedWriter = struct {
    in_process: bool = false,
    first_sn: i64 = 1,
    guid: types.Guid,
    locator: ?types.Locator,
    reliable: bool,
    ipc_capability: ?ipc_capability.Capability = null,
    /// Writer durability is stronger than volatile; historical replay applies.
    durable: bool = false,
    last_liveliness_ns: i64 = 0,
    /// Remote writer advertises DDS-Security payload/submessage protection.
    protected: bool = false,
    /// Reader crypto tokens announced to this writer.
    security_token_attempts: u8 = 0,
};

/// Receiver-specific key material shared with one matched remote reader.
pub const OriginKey = struct {
    key_id: u32,
    master_key: [32]u8,
};

/// Key material installed from a remote writer's crypto tokens.
pub const RemoteWriterKeys = struct {
    message: ?security_endpoint.KeyMaterial = null,
    payload: ?security_endpoint.KeyMaterial = null,
};

fn testRecord(gpa: std.mem.Allocator, reliability: qos.ReliabilityKind) !EndpointRecord {
    return .{
        .guid = .{},
        .participant_guid = .{},
        .kind = .writer,
        .topic_name = try gpa.dupe(u8, "topic"),
        .type_name = try gpa.dupe(u8, "type"),
        .reliability = reliability,
        .durability = .volatile_,
        .history_depth = 1,
    };
}

test "receive window is allocated on first use and reused" {
    const gpa = std.testing.allocator;
    var record = try testRecord(gpa, .reliable);
    defer record.deinit(gpa);
    try std.testing.expect(record.rx == null);
    const rx = try record.ensureRx(gpa);
    try std.testing.expect(rx.reliable);
    try std.testing.expect(record.rx == rx);
    try std.testing.expectEqual(rx, try record.ensureRx(gpa));
    // A later QoS refresh keeps the window but updates the reliability flag.
    rx.reliable = false;
    try std.testing.expect(!(try record.ensureRx(gpa)).reliable);
}

test "best-effort endpoint keeps the receive window unallocated" {
    const gpa = std.testing.allocator;
    var record = try testRecord(gpa, .best_effort);
    defer record.deinit(gpa);
    try std.testing.expect(record.rx == null);
    try std.testing.expect(!(try record.ensureRx(gpa)).reliable);
}
