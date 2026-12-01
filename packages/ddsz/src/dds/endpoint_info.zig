//! Snapshots of discovered participants and remote endpoints.

const std = @import("std");
const types = @import("../rtps/types.zig");
const spdp = @import("../discovery/spdp.zig");
const sedp = @import("../discovery/sedp.zig");
const qos = @import("qos.zig");
const property = @import("property.zig");
const content_filter = @import("content_filter.zig");
const data_tags = @import("data_tags.zig");

pub const DiscoveredParticipant = struct {
    guid_prefix: types.GuidPrefix,
    lease_duration: types.Duration,
    builtin_endpoints: u32,
    metatraffic_unicast: ?types.Locator = null,
    /// Every advertised IPv4 metatraffic unicast locator, in announcement
    /// order. Used to pick a locator reachable from a local interface.
    metatraffic_unicast_all: [spdp.max_extra_locators]types.Locator = undefined,
    metatraffic_unicast_all_count: usize = 0,
    metatraffic_unicast_v6: ?types.Locator = null,
    metatraffic_unicast_tcp: ?types.Locator = null,
    metatraffic_multicast: ?types.Locator = null,
    metatraffic_multicast_v6: ?types.Locator = null,
    default_unicast: ?types.Locator = null,
    /// Every advertised IPv4 default unicast locator, in announcement order.
    default_unicast_all: [spdp.max_extra_locators]types.Locator = undefined,
    default_unicast_all_count: usize = 0,
    default_unicast_v6: ?types.Locator = null,
    default_unicast_tcp: ?types.Locator = null,
    default_multicast: ?types.Locator = null,
    default_multicast_v6: ?types.Locator = null,
    last_seen_ns: i64 = 0,
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,
    user_data_buf: [128]u8 = undefined,
    user_data_len: usize = 0,
    last_reply_ns: i64 = 0,
    /// Secure SEDP reader tokens have been announced to this participant.
    security_reader_tokens_sent: u8 = 0,
    /// Participant security attributes advertised in SPDP.
    security_info: spdp.ParticipantSecurityInfo = .{},
    has_security_info: bool = false,
    /// Participant crypto tokens have been announced to this peer.
    security_participant_tokens_sent: u8 = 0,
    /// PMD secure endpoint crypto tokens have been announced to this peer.
    security_pmd_tokens_sent: u8 = 0,
    /// Tokens for the builtin secure discovery endpoints (SPDP) have been
    /// announced to this peer.
    security_secure_tokens_sent: u8 = 0,
    /// The security handshake with this peer completed; used to re-run
    /// endpoint matching once access-control information is available.
    security_authenticated: bool = false,

    pub fn name(self: *const DiscoveredParticipant) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn userData(self: *const DiscoveredParticipant) []const u8 {
        return self.user_data_buf[0..self.user_data_len];
    }
};

/// Snapshot of a remote endpoint discovered through SEDP. Strings are owned
/// by the snapshot; release with `Participant.freeEndpointSnapshot` or
/// `Participant.freeEndpointInfo`.
pub const RemoteEndpointInfo = struct {
    guid: types.Guid,
    kind: sedp.EndpointKind,
    topic_name: []u8,
    type_name: []u8,
    partition: []u8,
    user_data: []u8 = &.{},
    topic_data: []u8 = &.{},
    group_data: []u8 = &.{},
    reliability: qos.ReliabilityKind,
    durability: qos.DurabilityKind,
    history_depth: i32 = 0,
    deadline: types.Duration,
    latency_budget: types.Duration = .{},
    lifespan: types.Duration,
    liveliness: qos.Liveliness = .{},
    ownership: qos.OwnershipKind,
    ownership_strength: i32,
    transport_priority: i32 = 0,
    destination_order: qos.DestinationOrderKind,
    presentation: qos.Presentation,
    durability_service: qos.DurabilityService,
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
    data_representations: [4]u16 = [_]u16{0} ** 4,
    data_representation_count: usize = 0,
    /// Serialized XTypes TypeInformation advertised by the endpoint.
    type_information: []u8,
    /// Minimal type id advertised by the endpoint, when present.
    type_hash: ?[14]u8,
    /// SCC length/index when the type is in a recursive component.
    type_scc_length: i32 = 0,
    type_scc_index: i32 = 0,
    unicast: ?types.Locator,
    unicast_v6: ?types.Locator,
    unicast_tcp: ?types.Locator,
    multicast: ?types.Locator,
};
