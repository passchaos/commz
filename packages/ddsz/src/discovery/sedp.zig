//! SEDP: Simple Endpoint Discovery Protocol (RTPS 2.5 section 8.5.4).
//!
//! Publications and subscriptions are announced as DATA samples on the
//! built-in SEDP writers. Payloads use PL_CDR_LE, exactly like SPDP.

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("../rtps/types.zig");
const parameter = @import("../rtps/parameter.zig");
const xtypes = @import("../dds/xtypes.zig");
const qos = @import("../dds/qos.zig");
const property = @import("../dds/property.zig");
const content_filter = @import("../dds/content_filter.zig");
const data_tags = @import("../dds/data_tags.zig");

pub const EndpointKind = enum { writer, reader };

/// `PID_ENDPOINT_SECURITY_INFO` payload (DDS-Security 1.1 §7.3.1). The flag
/// values match CycloneDDS `nn_security_info_t`/`ddsi_plist.h`.
pub const EndpointSecurityInfo = struct {
    security_attributes: u32 = 0,
    plugin_security_attributes: u32 = 0,

    pub const is_valid: u32 = 1 << 31;
    pub const read_protected: u32 = 1 << 0;
    pub const write_protected: u32 = 1 << 1;
    pub const discovery_protected: u32 = 1 << 2;
    pub const submessage_protected: u32 = 1 << 3;
    pub const payload_protected: u32 = 1 << 4;
    pub const key_protected: u32 = 1 << 5;
    pub const liveliness_protected: u32 = 1 << 6;

    pub const plugin_submessage_encrypted: u32 = 1 << 0;
    pub const plugin_payload_encrypted: u32 = 1 << 1;
    pub const plugin_submessage_origin_authenticated: u32 = 1 << 2;
    /// `DDS_SECURITY_ENDPOINT_ATTRIBUTES_FLAG_IS_VALID` shares bit 31.
    pub const plugin_is_valid: u32 = 1 << 31;

    /// Attributes used for user endpoints under the DDS-Security default
    /// governance (discovery/liveliness metadata and data protection
    /// ENCRYPT). The values match CycloneDDS's access-control plugin so the
    /// `SECURITY_INFO_COMPATIBLE` masks are equal.
    pub fn encryptedData() EndpointSecurityInfo {
        return .{
            .security_attributes = is_valid |
                discovery_protected |
                submessage_protected |
                payload_protected |
                key_protected |
                liveliness_protected,
            .plugin_security_attributes = plugin_is_valid |
                plugin_submessage_encrypted |
                plugin_payload_encrypted,
        };
    }

    pub fn hasProtection(self: EndpointSecurityInfo) bool {
        if ((self.security_attributes & is_valid) == 0) return false;
        return (self.security_attributes & (submessage_protected | payload_protected)) != 0;
    }

    pub fn payloadEncrypted(self: EndpointSecurityInfo) bool {
        return (self.security_attributes & is_valid) != 0 and
            (self.security_attributes & payload_protected) != 0 and
            (self.plugin_security_attributes & plugin_payload_encrypted) != 0;
    }

    pub fn submessageEncrypted(self: EndpointSecurityInfo) bool {
        return (self.security_attributes & is_valid) != 0 and
            (self.security_attributes & submessage_protected) != 0 and
            (self.plugin_security_attributes & plugin_submessage_encrypted) != 0;
    }
};

pub const EndpointInfo = struct {
    guid: types.Guid,
    participant_guid: types.Guid,
    kind: EndpointKind,
    topic_name: []const u8,
    type_name: []const u8,
    qos: qos.WriterQos = .{},
    /// Reader-side TypeConsistencyEnforcement policy (subscription data).
    type_consistency: qos.TypeConsistency = .{},
    /// Reader suppresses positive ACKs (DisablePositiveACKsQosPolicy).
    disable_positive_acks: bool = false,
    /// Serialized XTypes TypeInformation (PID_TYPE_INFORMATION).
    type_information: ?[]const u8 = null,
    unicast_locator: ?types.Locator = null,
    /// Additional IPv4 unicast locators for the participant's other
    /// interfaces. Null entries terminate the list.
    unicast_locator_extra: [8]?types.Locator = .{null} ** 8,
    unicast_locator_v6: ?types.Locator = null,
    unicast_locator_tcp: ?types.Locator = null,
    multicast_locator: ?types.Locator = null,
    entity_name: []const u8 = "",
    security_info: ?EndpointSecurityInfo = null,
    /// Reader content filter advertised through PID_CONTENT_FILTER_PROPERTY.
    content_filter: ?content_filter.Property = null,
    /// DDS-Security data tags advertised through PID_DATA_TAGS.
    data_tags: []const data_tags.Tag = &.{},
    /// Maximum serialized sample size including encapsulation, 0 when unknown.
    type_max_size: u32 = 0,
    protocol_version: [2]u8 = types.PROTOCOL_VERSION,
    vendor_id: [2]u8 = types.VENDOR_ID,
};

fn addReliability(b: *parameter.Builder, value: qos.Reliability) cdr.Error!void {
    const h = try b.begin(parameter.PID_RELIABILITY);
    var enc = cdr.Encoder.init(b.gpa, b.buf, b.endian);
    try enc.writeU32(@intFromEnum(value.kind));
    try value.max_blocking_time.write(&enc);
    try b.finish(h);
}

fn addDurability(b: *parameter.Builder, value: qos.Durability) cdr.Error!void {
    const h = try b.begin(parameter.PID_DURABILITY);
    var enc = cdr.Encoder.init(b.gpa, b.buf, b.endian);
    try enc.writeU32(@intFromEnum(value.kind));
    try b.finish(h);
}

fn addHistory(b: *parameter.Builder, value: qos.History) cdr.Error!void {
    const h = try b.begin(parameter.PID_HISTORY);
    var enc = cdr.Encoder.init(b.gpa, b.buf, b.endian);
    try enc.writeU32(@intFromEnum(value.kind));
    try enc.writeI32(value.depth);
    try b.finish(h);
}

fn addResourceLimits(b: *parameter.Builder, value: qos.ResourceLimits) cdr.Error!void {
    const h = try b.begin(parameter.PID_RESOURCE_LIMITS);
    var enc = cdr.Encoder.init(b.gpa, b.buf, b.endian);
    try enc.writeU32(value.max_samples);
    try enc.writeU32(value.max_instances);
    try enc.writeU32(value.max_samples_per_instance);
    try b.finish(h);
}

fn addDurabilityService(b: *parameter.Builder, value: qos.DurabilityService) cdr.Error!void {
    const h = try b.begin(parameter.PID_DURABILITY_SERVICE);
    var enc = cdr.Encoder.init(b.gpa, b.buf, b.endian);
    try value.cleanup_delay.write(&enc);
    try enc.writeU32(@intFromEnum(value.history.kind));
    try enc.writeI32(value.history.depth);
    try enc.writeU32(value.max_samples);
    try enc.writeU32(value.max_instances);
    try enc.writeU32(value.max_samples_per_instance);
    try b.finish(h);
}

fn addLiveliness(b: *parameter.Builder, value: qos.Liveliness) cdr.Error!void {
    const h = try b.begin(parameter.PID_LIVELINESS);
    var enc = cdr.Encoder.init(b.gpa, b.buf, b.endian);
    try enc.writeU32(@intFromEnum(value.kind));
    try value.lease_duration.write(&enc);
    try b.finish(h);
}

/// Serialize a complete publication or subscription DATA payload.
pub fn writeEndpointData(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    info: EndpointInfo,
) cdr.Error!void {
    _ = try cdr.beginEncapsulated(gpa, buf, .pl_cdr_le);
    var b = parameter.Builder.init(gpa, buf, .little);
    try b.addGuid(parameter.PID_ENDPOINT_GUID, info.guid);
    try b.addGuid(parameter.PID_PARTICIPANT_GUID, info.participant_guid);
    try b.addString(parameter.PID_TOPIC_NAME, info.topic_name);
    try b.addString(parameter.PID_TYPE_NAME, info.type_name);
    try addReliability(&b, info.qos.reliability);
    try addDurability(&b, info.qos.durability);
    try addHistory(&b, info.qos.history);
    try addResourceLimits(&b, info.qos.resource_limits);
    if (info.qos.durability_service.enabled) try addDurabilityService(&b, info.qos.durability_service);
    try b.addU32(parameter.PID_OWNERSHIP, @intFromEnum(info.qos.ownership));
    if (info.kind == .writer) {
        try b.addI32(parameter.PID_OWNERSHIP_STRENGTH, info.qos.ownership_strength);
        if (info.qos.transport_priority != 0) {
            try b.addI32(parameter.PID_TRANSPORT_PRIORITY, info.qos.transport_priority);
        }
    }
    try b.addU32(parameter.PID_DESTINATION_ORDER, @intFromEnum(info.qos.destination_order));
    try addLiveliness(&b, info.qos.liveliness);
    try b.addDuration(parameter.PID_DEADLINE, info.qos.deadline);
    try b.addDuration(parameter.PID_LATENCY_BUDGET, info.qos.latency_budget);
    try b.addDuration(parameter.PID_LIFESPAN, info.qos.lifespan);
    // TIME_BASED_FILTER is a reader-only policy; the RTPS publication builtin
    // topic data does not define it. CycloneDDS rejects publication data that
    // carries it.
    if (info.kind == .reader) try b.addDuration(parameter.PID_TIME_BASED_FILTER, info.qos.time_based_filter);
    try b.addSequenceU16(parameter.PID_DATA_REPRESENTATION, &.{info.qos.data_representation});
    if (info.disable_positive_acks) {
        // FastDDS serializes this parameter as a 4-byte boolean and requires
        // both endpoints to enable the policy for a match.
        try b.addU32(parameter.PID_DISABLE_POSITIVE_ACKS, 1);
    }
    if (info.kind == .reader) {
        var tc: [8]u8 = .{0} ** 8;
        std.mem.writeInt(u16, tc[0..2], @intFromEnum(info.type_consistency.kind), .little);
        tc[2] = @intFromBool(info.type_consistency.ignore_sequence_bounds);
        tc[3] = @intFromBool(info.type_consistency.ignore_string_bounds);
        tc[4] = @intFromBool(info.type_consistency.ignore_member_names);
        tc[5] = @intFromBool(info.type_consistency.prevent_type_widening);
        tc[6] = @intFromBool(info.type_consistency.force_type_validation);
        try b.addRaw(parameter.PID_TYPE_CONSISTENCY_ENFORCEMENT, &tc);
    }
    {
        const h = try b.begin(parameter.PID_PARTITION);
        var enc = cdr.Encoder.init(b.gpa, b.buf, b.endian);
        // PID_PARTITION is a string sequence; the internal QoS stores the
        // names comma-separated. An empty list is the default partition.
        var count: u32 = 0;
        if (info.qos.partition.len != 0) {
            var counter = std.mem.splitScalar(u8, info.qos.partition, ',');
            while (counter.next()) |name| {
                if (name.len != 0) count += 1;
            }
        }
        try enc.writeU32(count);
        if (count > 0) {
            var names = std.mem.splitScalar(u8, info.qos.partition, ',');
            while (names.next()) |name| {
                if (name.len != 0) try enc.writeString(name);
            }
        }
        try b.finish(h);
    }
    {
        const h = try b.begin(parameter.PID_PRESENTATION);
        var enc = cdr.Encoder.init(b.gpa, b.buf, b.endian);
        try enc.writeU32(@intFromEnum(info.qos.presentation.access_scope));
        try enc.writeBool(info.qos.presentation.coherent_access);
        try enc.writeBool(info.qos.presentation.ordered_access);
        try b.finish(h);
    }
    if (info.qos.user_data.len != 0) try b.addSequenceU8(parameter.PID_USER_DATA, info.qos.user_data);
    if (info.qos.topic_data.len != 0) try b.addSequenceU8(parameter.PID_TOPIC_DATA, info.qos.topic_data);
    if (info.qos.group_data.len != 0) try b.addSequenceU8(parameter.PID_GROUP_DATA, info.qos.group_data);
    if (!info.qos.properties.isEmpty()) {
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(gpa);
        try property.encode(gpa, &encoded, info.qos.properties, .little);
        try b.addRaw(parameter.PID_PROPERTY_LIST, encoded.items);
    }
    if (info.data_tags.len != 0) {
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(gpa);
        try data_tags.encode(gpa, &encoded, info.data_tags, b.endian);
        try b.addRaw(parameter.PID_DATA_TAGS, encoded.items);
    }
    if (info.type_max_size != 0) {
        try b.addU32(parameter.PID_TYPE_MAX_SIZE_SERIALIZED, info.type_max_size);
    }
    if (info.unicast_locator) |locator| {
        try b.addLocator(parameter.PID_UNICAST_LOCATOR, locator);
    }
    for (info.unicast_locator_extra) |maybe_locator| {
        const locator = maybe_locator orelse break;
        try b.addLocator(parameter.PID_UNICAST_LOCATOR, locator);
    }
    if (info.unicast_locator_v6) |locator| {
        try b.addLocator(parameter.PID_UNICAST_LOCATOR, locator);
    }
    if (info.unicast_locator_tcp) |locator| {
        try b.addLocator(parameter.PID_UNICAST_LOCATOR, locator);
    }
    if (info.multicast_locator) |locator| {
        try b.addLocator(parameter.PID_MULTICAST_LOCATOR, locator);
    }
    if (info.entity_name.len != 0) try b.addString(parameter.PID_ENTITY_NAME, info.entity_name);
    if (info.kind == .reader) {
        // CycloneDDS rejects readers that expect inline QoS.
        try b.addBool(parameter.PID_EXPECTS_INLINE_QOS, false);
    }
    try b.addRaw(parameter.PID_PROTOCOL_VERSION, &.{
        info.protocol_version[0], info.protocol_version[1], 0, 0,
    });
    try b.addRaw(parameter.PID_VENDOR_ID, &.{ info.vendor_id[0], info.vendor_id[1], 0, 0 });
    if (info.security_info) |sec| {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], sec.security_attributes, b.endian);
        std.mem.writeInt(u32, bytes[4..8], sec.plugin_security_attributes, b.endian);
        try b.addRaw(parameter.PID_ENDPOINT_SECURITY_INFO, &bytes);
    }
    if (info.type_information) |type_info| {
        if (type_info.len != 0) try b.addRaw(parameter.PID_TYPE_INFORMATION, type_info);
    }
    if (info.content_filter) |filter| {
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(b.gpa);
        try content_filter.encode(b.gpa, &encoded, filter, b.endian);
        try b.addRaw(parameter.PID_CONTENT_FILTER_PROPERTY, encoded.items);
    }
    try b.addSentinel();
}

pub const ParsedEndpoint = struct {
    guid: types.Guid = .{},
    participant_guid: types.Guid = .{},
    topic_name: []const u8 = "",
    type_name: []const u8 = "",
    reliability: qos.ReliabilityKind = .best_effort,
    durability: qos.DurabilityKind = .volatile_,
    history_kind: qos.HistoryKind = .keep_last,
    history_depth: i32 = 1,
    durability_service: qos.DurabilityService = .{},
    unicast_locators: [4]types.Locator = undefined,
    unicast_count: usize = 0,
    multicast_locators: [4]types.Locator = undefined,
    multicast_count: usize = 0,
    data_representation: u16 = 0,
    type_consistency: qos.TypeConsistency = .{},
    disable_positive_acks: bool = false,
    data_representations: [4]u16 = undefined,
    data_representation_count: usize = 0,
    deadline: types.Duration = types.Duration.infinite,
    latency_budget: types.Duration = .{},
    lifespan: types.Duration = types.Duration.infinite,
    time_based_filter: types.Duration = .{},
    ownership: qos.OwnershipKind = .shared,
    ownership_strength: i32 = 0,
    transport_priority: i32 = 0,
    destination_order: qos.DestinationOrderKind = .reception,
    liveliness: qos.Liveliness = .{},
    presentation: qos.Presentation = .{},
    user_data: []const u8 = "",
    topic_data: []const u8 = "",
    group_data: []const u8 = "",
    /// Serialized PropertyQosPolicy; borrows from the payload.
    properties_raw: []const u8 = "",
    /// Decoded PID_DATA_TAGS; borrows from the payload.
    data_tags: ?data_tags.View = null,
    /// PID_DATA_TAGS was present but malformed. Access control cannot be
    /// evaluated without the tags, so the endpoint must be ignored.
    data_tags_invalid: bool = false,
    /// PID_TYPE_MAX_SIZE_SERIALIZED (including the encapsulation header).
    type_max_size: u32 = 0,
    entity_name: []const u8 = "",
    /// Partition names as they appear on the wire (string sequence).
    partition_names: [8][]const u8 = undefined,
    partition_count: usize = 0,
    expects_inline_qos: bool = false,
    /// Serialized XTypes TypeInformation; borrows from the payload.
    type_information: []const u8 = "",
    security_info: EndpointSecurityInfo = .{},
    has_security_info: bool = false,
    has_guid: bool = false,
    has_topic: bool = false,
    has_type: bool = false,
    has_reliability: bool = false,
    has_durability: bool = false,
    /// An unrecognized PID carried PID_UNRECOGNIZED_INCOMPATIBLE_FLAG; the
    /// endpoint must not be matched (RTPS 2.5 §9.6.4.11).
    has_incompatible_param: bool = false,
    /// Reader content filter; borrows from the payload.
    content_filter: ?content_filter.View = null,

    pub fn firstUnicast(self: *const ParsedEndpoint) ?types.Locator {
        if (self.unicast_count == 0) return null;
        return self.unicast_locators[0];
    }

    pub fn firstUnicastOfKind(self: *const ParsedEndpoint, kind: i32) ?types.Locator {
        for (self.unicast_locators[0..self.unicast_count]) |locator| {
            if (locator.kind == kind) return locator;
        }
        return null;
    }
};

/// Parse a publication/subscription DATA payload. Returned strings borrow
/// from `payload`.
pub fn parseEndpointData(payload: []const u8) cdr.Error!ParsedEndpoint {
    const hdr = try cdr.parseEncapsulation(payload);
    if (payload.len < cdr.ENCAPSULATION_SIZE) return error.EndOfBuffer;
    const endian = hdr.representation.endian();
    var out = ParsedEndpoint{};
    var it = parameter.Iterator{ .data = payload[cdr.ENCAPSULATION_SIZE..], .endian = endian };
    while (try it.next()) |param| {
        switch (param.id) {
            parameter.PID_ENDPOINT_GUID => {
                out.guid = try parameter.readGuid(param.value, endian);
                out.has_guid = true;
            },
            parameter.PID_PARTICIPANT_GUID => {
                out.participant_guid = try parameter.readGuid(param.value, endian);
            },
            parameter.PID_TOPIC_NAME => {
                out.topic_name = try parameter.readString(param.value, endian);
                out.has_topic = true;
            },
            parameter.PID_TYPE_NAME => {
                out.type_name = try parameter.readString(param.value, endian);
                out.has_type = true;
            },
            parameter.PID_RELIABILITY => {
                out.reliability = std.enums.fromInt(qos.ReliabilityKind, try parameter.readU32(param.value, endian)) orelse .best_effort;
                out.has_reliability = true;
            },
            parameter.PID_DURABILITY => {
                out.durability = std.enums.fromInt(qos.DurabilityKind, try parameter.readU32(param.value, endian)) orelse .volatile_;
                out.has_durability = true;
            },
            parameter.PID_HISTORY => {
                var dec = cdr.Decoder.init(param.value, endian);
                out.history_kind = std.enums.fromInt(qos.HistoryKind, try dec.readU32()) orelse .keep_last;
                out.history_depth = try dec.readI32();
            },
            parameter.PID_TYPE_CONSISTENCY_ENFORCEMENT => {
                if (param.value.len >= 2) {
                    const raw_kind = std.mem.readInt(u16, param.value[0..2], endian);
                    const kind = std.enums.fromInt(qos.TypeConsistency.Kind, raw_kind) orelse
                        qos.TypeConsistency.Kind.allow_type_coercion;
                    var tc = qos.TypeConsistency{ .kind = kind };
                    if (param.value.len >= 7) {
                        tc.ignore_sequence_bounds = param.value[2] != 0;
                        tc.ignore_string_bounds = param.value[3] != 0;
                        tc.ignore_member_names = param.value[4] != 0;
                        tc.prevent_type_widening = param.value[5] != 0;
                        tc.force_type_validation = param.value[6] != 0;
                    }
                    out.type_consistency = tc.effective();
                }
            },
            parameter.PID_TYPE_INFORMATION => {
                out.type_information = param.value;
            },
            parameter.PID_ENDPOINT_SECURITY_INFO => {
                if (param.value.len >= 8) {
                    out.security_info = .{
                        .security_attributes = try parameter.readU32(param.value[0..4], endian),
                        .plugin_security_attributes = try parameter.readU32(param.value[4..8], endian),
                    };
                    out.has_security_info = true;
                }
            },
            parameter.PID_DURABILITY_SERVICE => {
                var dec = cdr.Decoder.init(param.value, endian);
                out.durability_service.enabled = true;
                out.durability_service.cleanup_delay = types.Duration.read(&dec) catch types.Duration{};
                const kind = dec.readU32() catch 0;
                out.durability_service.history.kind = std.enums.fromInt(qos.HistoryKind, kind) orelse .keep_last;
                out.durability_service.history.depth = dec.readI32() catch 1;
                out.durability_service.max_samples = dec.readU32() catch 0;
                out.durability_service.max_instances = dec.readU32() catch 0;
                out.durability_service.max_samples_per_instance = dec.readU32() catch 0;
            },
            parameter.PID_UNICAST_LOCATOR, parameter.PID_DEFAULT_UNICAST_LOCATOR => {
                const locator = try parameter.readLocator(param.value, endian);
                if ((locator.kind == types.Locator.kind_udp_v4 or locator.kind == types.Locator.kind_udp_v6 or
                    locator.kind == types.Locator.kind_tcp_v4) and
                    out.unicast_count < out.unicast_locators.len)
                {
                    out.unicast_locators[out.unicast_count] = locator;
                    out.unicast_count += 1;
                }
            },
            parameter.PID_MULTICAST_LOCATOR, parameter.PID_DEFAULT_MULTICAST_LOCATOR => {
                const locator = try parameter.readLocator(param.value, endian);
                if (locator.kind == types.Locator.kind_udp_v4 and out.multicast_count < out.multicast_locators.len) {
                    out.multicast_locators[out.multicast_count] = locator;
                    out.multicast_count += 1;
                }
            },
            parameter.PID_DATA_REPRESENTATION => {
                const bytes = try parameter.readSequenceU16(param.value, endian);
                var index: usize = 0;
                while (index + 2 <= bytes.len and out.data_representation_count < out.data_representations.len) : (index += 2) {
                    const value = std.mem.readInt(u16, bytes[index..][0..2], endian);
                    out.data_representations[out.data_representation_count] = value;
                    out.data_representation_count += 1;
                }
                if (out.data_representation_count > 0) out.data_representation = out.data_representations[0];
            },
            parameter.PID_DISABLE_POSITIVE_ACKS => {
                // FastDDS writes a 4-byte boolean; accept a 1-byte value too.
                if (param.value.len >= 4) {
                    out.disable_positive_acks = (parameter.readU32(param.value, endian) catch 0) != 0;
                } else if (param.value.len >= 1) {
                    out.disable_positive_acks = param.value[0] != 0;
                }
            },
            parameter.PID_DESTINATION_ORDER => {
                out.destination_order = std.enums.fromInt(qos.DestinationOrderKind, try parameter.readU32(param.value, endian)) orelse .reception;
            },
            parameter.PID_OWNERSHIP => {
                out.ownership = std.enums.fromInt(qos.OwnershipKind, try parameter.readU32(param.value, endian)) orelse .shared;
            },
            parameter.PID_OWNERSHIP_STRENGTH => {
                out.ownership_strength = try parameter.readI32(param.value, endian);
            },
            parameter.PID_TRANSPORT_PRIORITY => {
                out.transport_priority = try parameter.readI32(param.value, endian);
            },
            parameter.PID_DEADLINE => {
                out.deadline = try parameter.readDuration(param.value, endian);
            },
            parameter.PID_LATENCY_BUDGET => {
                out.latency_budget = try parameter.readDuration(param.value, endian);
            },
            parameter.PID_LIVELINESS => {
                out.liveliness.kind = std.enums.fromInt(qos.LivelinessKind, try parameter.readU32(param.value, endian)) orelse .automatic;
                if (param.value.len >= 12) {
                    out.liveliness.lease_duration = try parameter.readDuration(param.value[4..], endian);
                }
            },
            parameter.PID_LIFESPAN => {
                out.lifespan = try parameter.readDuration(param.value, endian);
            },
            parameter.PID_TIME_BASED_FILTER => {
                out.time_based_filter = try parameter.readDuration(param.value, endian);
            },
            parameter.PID_ENTITY_NAME => {
                out.entity_name = try parameter.readString(param.value, endian);
            },
            parameter.PID_PARTITION => {
                var dec = cdr.Decoder.init(param.value, endian);
                const count = dec.readU32() catch 0;
                var i: u32 = 0;
                while (i < count and out.partition_count < out.partition_names.len) : (i += 1) {
                    out.partition_names[out.partition_count] = dec.readString() catch break;
                    out.partition_count += 1;
                }
            },
            parameter.PID_PRESENTATION => {
                var dec = cdr.Decoder.init(param.value, endian);
                const scope = dec.readU32() catch 0;
                out.presentation.access_scope = std.enums.fromInt(qos.PresentationScope, scope) orelse .instance;
                out.presentation.coherent_access = dec.readBool() catch false;
                out.presentation.ordered_access = dec.readBool() catch false;
            },
            parameter.PID_USER_DATA => {
                out.user_data = parameter.readSequenceU8(param.value, endian) catch "";
            },
            parameter.PID_TOPIC_DATA => {
                out.topic_data = parameter.readSequenceU8(param.value, endian) catch "";
            },
            parameter.PID_GROUP_DATA => {
                out.group_data = parameter.readSequenceU8(param.value, endian) catch "";
            },
            parameter.PID_PROPERTY_LIST => {
                out.properties_raw = param.value;
            },
            parameter.PID_DATA_TAGS => {
                out.data_tags = data_tags.decode(param.value, endian) catch blk: {
                    out.data_tags_invalid = true;
                    break :blk null;
                };
            },
            parameter.PID_TYPE_MAX_SIZE_SERIALIZED => {
                out.type_max_size = parameter.readU32(param.value, endian) catch 0;
            },
            parameter.PID_EXPECTS_INLINE_QOS => {
                out.expects_inline_qos = try parameter.readBool(param.value, endian);
            },
            parameter.PID_DOMAIN_TAG => {
                // Participant-only parameter: recognized, so the incompatible
                // flag it carries in its PID value does not apply here.
            },
            parameter.PID_CONTENT_FILTER_PROPERTY => {
                out.content_filter = content_filter.decode(param.value, endian) catch null;
            },
            else => {
                // RTPS 2.5 §9.6.4.11: an unrecognized PID with the
                // incompatible flag makes the endpoint data unusable.
                if ((param.id & parameter.PID_UNRECOGNIZED_INCOMPATIBLE_FLAG) != 0) {
                    out.has_incompatible_param = true;
                }
            },
        }
    }
    // RTPS publication defaults are reliable; subscriptions default to
    // best effort. FastDDS omits policies that equal those wire defaults.
    if (!out.has_reliability and out.has_guid and out.guid.entity.isWriter()) out.reliability = .reliable;
    return out;
}

test "SEDP publication round trip" {
    const info = EndpointInfo{
        .guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.userWriter(7, false)),
        .participant_guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/topic",
        .type_name = "DdszSample",
        .unicast_locator = types.Locator.udpV4(.{ 192, 168, 1, 2 }, 7411),
        .entity_name = "writer-7",
        .type_information = &.{ 0xde, 0xad, 0xbe, 0xef },
        .security_info = EndpointSecurityInfo.encryptedData(),
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .durability = .{ .kind = .volatile_ },
            .partition = "alpha,gamma",
            .presentation = .{ .access_scope = .group, .coherent_access = true, .ordered_access = true },
            .user_data = &.{ 1, 2, 3 },
            .topic_data = &.{ 4, 5 },
            .group_data = &.{6},
            .durability_service = .{
                .enabled = true,
                .cleanup_delay = types.Duration.fromMillis(250),
                .history = .{ .kind = .keep_last, .depth = 7 },
                .max_samples = 42,
                .max_instances = 3,
                .max_samples_per_instance = 11,
            },
        },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try writeEndpointData(std.testing.allocator, &buf, info);

    const parsed = try parseEndpointData(buf.items);
    try std.testing.expect(parsed.has_guid and parsed.has_topic and parsed.has_type);
    try std.testing.expect(parsed.guid.eql(info.guid));
    try std.testing.expectEqualStrings("ddsz/topic", parsed.topic_name);
    try std.testing.expectEqualStrings("DdszSample", parsed.type_name);
    try std.testing.expectEqual(qos.ReliabilityKind.reliable, parsed.reliability);
    try std.testing.expectEqual(qos.DurabilityKind.volatile_, parsed.durability);
    try std.testing.expectEqual(@as(usize, 1), parsed.unicast_count);
    try std.testing.expect(parsed.unicast_locators[0].eql(info.unicast_locator.?));
    try std.testing.expectEqualStrings("writer-7", parsed.entity_name);
    try std.testing.expectEqual(@as(usize, 2), parsed.partition_count);
    try std.testing.expectEqualStrings("alpha", parsed.partition_names[0]);
    try std.testing.expectEqualStrings("gamma", parsed.partition_names[1]);
    try std.testing.expectEqual(qos.PresentationScope.group, parsed.presentation.access_scope);
    try std.testing.expect(parsed.presentation.coherent_access);
    try std.testing.expect(parsed.presentation.ordered_access);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, parsed.user_data);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5 }, parsed.topic_data);
    try std.testing.expectEqualSlices(u8, &.{6}, parsed.group_data);
    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, parsed.type_information);
    try std.testing.expect(parsed.has_security_info);
    // Values CycloneDDS advertises for user endpoints under its default
    // governance; SECURITY_INFO_COMPATIBLE requires the masks to match.
    try std.testing.expectEqual(@as(u32, 0x8000007c), parsed.security_info.security_attributes);
    try std.testing.expectEqual(@as(u32, 0x80000003), parsed.security_info.plugin_security_attributes);
    try std.testing.expect(parsed.security_info.hasProtection());
    try std.testing.expect(parsed.security_info.payloadEncrypted());
    try std.testing.expect(parsed.security_info.submessageEncrypted());
    try std.testing.expect(parsed.durability_service.enabled);
    try std.testing.expectEqual(qos.HistoryKind.keep_last, parsed.durability_service.history.kind);
    try std.testing.expectEqual(@as(i32, 7), parsed.durability_service.history.depth);
    try std.testing.expectEqual(@as(u32, 42), parsed.durability_service.max_samples);
    try std.testing.expectEqual(@as(u32, 3), parsed.durability_service.max_instances);
    try std.testing.expectEqual(@as(u32, 11), parsed.durability_service.max_samples_per_instance);
    try std.testing.expectEqual(@as(i64, 250 * std.time.ns_per_ms), parsed.durability_service.cleanup_delay.toNanos());
}

test "SEDP subscription carries type consistency enforcement" {
    const info = EndpointInfo{
        .guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.userReader(7, false)),
        .participant_guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.participant),
        .kind = .reader,
        .topic_name = "ddsz/bounded",
        .type_name = "BoundedSample",
        .type_consistency = .{
            .kind = .disallow_type_coercion,
            .ignore_sequence_bounds = false,
            .ignore_string_bounds = false,
            .ignore_member_names = false,
            .prevent_type_widening = true,
            .force_type_validation = true,
        },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try writeEndpointData(std.testing.allocator, &buf, info);

    // Wire layout matches CycloneDDS/FastDDS: u16 kind, five option octets,
    // one padding byte (PID length 8).
    var params = parameter.Iterator{
        .data = buf.items[cdr.ENCAPSULATION_SIZE..],
        .endian = .little,
    };
    var found_wire = false;
    while (try params.next()) |param| {
        if (param.id != parameter.PID_TYPE_CONSISTENCY_ENFORCEMENT) continue;
        try std.testing.expectEqualSlices(
            u8,
            &.{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00 },
            param.value[0..8],
        );
        found_wire = true;
    }
    try std.testing.expect(found_wire);

    const parsed = try parseEndpointData(buf.items);
    try std.testing.expectEqual(qos.TypeConsistency.Kind.disallow_type_coercion, parsed.type_consistency.kind);
    try std.testing.expect(!parsed.type_consistency.ignore_sequence_bounds);
    try std.testing.expect(!parsed.type_consistency.ignore_string_bounds);
    try std.testing.expect(!parsed.type_consistency.ignore_member_names);
    try std.testing.expect(parsed.type_consistency.prevent_type_widening);
    try std.testing.expect(parsed.type_consistency.force_type_validation);
}

test "SEDP subscription default type consistency matches DDS defaults" {
    const info = EndpointInfo{
        .guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.userReader(8, false)),
        .participant_guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.participant),
        .kind = .reader,
        .topic_name = "ddsz/bounded",
        .type_name = "BoundedSample",
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try writeEndpointData(std.testing.allocator, &buf, info);

    const parsed = try parseEndpointData(buf.items);
    try std.testing.expectEqual(qos.TypeConsistency.Kind.allow_type_coercion, parsed.type_consistency.kind);
    try std.testing.expect(parsed.type_consistency.ignore_sequence_bounds);
    try std.testing.expect(parsed.type_consistency.ignore_string_bounds);
    try std.testing.expect(!parsed.type_consistency.ignore_member_names);
    try std.testing.expect(!parsed.type_consistency.prevent_type_widening);
    try std.testing.expect(!parsed.type_consistency.force_type_validation);
}

test "SEDP subscription advertises disable positive acks" {
    const info = EndpointInfo{
        .guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.userReader(9, false)),
        .participant_guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.participant),
        .kind = .reader,
        .topic_name = "ddsz/positive-acks",
        .type_name = "TestSample",
        .disable_positive_acks = true,
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try writeEndpointData(std.testing.allocator, &buf, info);

    var params = parameter.Iterator{
        .data = buf.items[cdr.ENCAPSULATION_SIZE..],
        .endian = .little,
    };
    var found_wire = false;
    while (try params.next()) |param| {
        if (param.id != parameter.PID_DISABLE_POSITIVE_ACKS) continue;
        try std.testing.expectEqual(@as(usize, 4), param.value.len);
        try std.testing.expectEqual(@as(u32, 1), try parameter.readU32(param.value, .little));
        found_wire = true;
    }
    try std.testing.expect(found_wire);

    const parsed = try parseEndpointData(buf.items);
    try std.testing.expect(parsed.disable_positive_acks);
}

test "SEDP endpoint properties round trip" {
    const info = EndpointInfo{
        .guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.userWriter(10, true)),
        .participant_guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/properties",
        .type_name = "TestSample",
        .qos = .{
            .transport_priority = 7,
            .properties = .{
                .properties = &.{.{ .name = "ddsz.test", .value = "alpha" }},
                .binary_properties = &.{.{ .name = "blob", .value = &.{ 1, 2, 3 } }},
            },
        },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try writeEndpointData(std.testing.allocator, &buf, info);

    const parsed = try parseEndpointData(buf.items);
    try std.testing.expectEqual(@as(i32, 7), parsed.transport_priority);
    try std.testing.expect(parsed.properties_raw.len != 0);
    var decoded = try property.decode(std.testing.allocator, parsed.properties_raw, .little);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("alpha", decoded.find("ddsz.test").?);
    try std.testing.expectEqual(@as(usize, 1), decoded.binary_count);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, decoded.binary_properties[0].value);
}

test "SEDP flags unrecognized incompatible parameters" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    _ = try cdr.beginEncapsulated(std.testing.allocator, &buf, .pl_cdr_le);
    var pb = parameter.Builder.init(std.testing.allocator, &buf, .little);
    try pb.addRaw(0x4015, &.{ 1, 2, 3, 4 });
    try pb.addSentinel();
    const incompatible = try parseEndpointData(buf.items);
    try std.testing.expect(incompatible.has_incompatible_param);

    buf.clearRetainingCapacity();
    _ = try cdr.beginEncapsulated(std.testing.allocator, &buf, .pl_cdr_le);
    // Reserved PID without the flag and the recognized domain-tag PID must
    // not make the endpoint incompatible.
    try pb.addRaw(0x0036, &.{ 1, 2, 3, 4 });
    try pb.addString(parameter.PID_DOMAIN_TAG, "alpha");
    try pb.addSentinel();
    const compatible = try parseEndpointData(buf.items);
    try std.testing.expect(!compatible.has_incompatible_param);
}

test "SEDP parses a captured CycloneDDS publication" {
    // Payload of the SEDP publication captured from CycloneDDS 0.10.5 for
    // topic DDSPerfCPUStats / type CPUStats.
    const hex =
        "0003000005001400100000004444535065726643505553746174730007001000" ++
        "0900000043505553746174730000000073000800020000000000020075009400" ++
        "9000000001100040400000003c00000014000000f127c902397800af12dc1aff" ++
        "0c1212009a000000010000001c0000000100000014000000f191f354b8e134e4" ++
        "2f8d513e316e88004700000002100040400000003c00000014000000f259c345" ++
        "a058a7fd92f6669f2a279b00f2000000010000001c0000000100000014000000" ++
        "f28383ddd15723cf04f58796fd2fb90074000000150004000201000016000400" ++
        "011000005a0010000110ceb807ebb020ae516354000008020c80040001000000" ++
        "01000000";
    const bytes = try std.testing.allocator.alloc(u8, hex.len / 2);
    defer std.testing.allocator.free(bytes);
    _ = try std.fmt.hexToBytes(bytes, hex);

    const parsed = try parseEndpointData(bytes);
    try std.testing.expect(parsed.has_guid);
    try std.testing.expect(parsed.has_topic);
    try std.testing.expect(parsed.has_type);
    try std.testing.expectEqualStrings("DDSPerfCPUStats", parsed.topic_name);
    try std.testing.expectEqualStrings("CPUStats", parsed.type_name);
    try std.testing.expectEqual(types.EntityId.fromU32(0x00000802), parsed.guid.entity);
    try std.testing.expectEqual(@as(usize, 148), parsed.type_information.len);
    const type_info = xtypes.parseTypeInformation(parsed.type_information).?;
    try std.testing.expectEqual(@as(u8, xtypes.EK_MINIMAL), type_info.minimal.hash.kind);
    try std.testing.expectEqualSlices(u8, &.{ 0x27, 0xc9, 0x02, 0x39, 0x78, 0x00, 0xaf, 0x12, 0xdc, 0x1a, 0xff, 0x0c, 0x12, 0x12 }, &type_info.minimal.hash.bytes);
    try std.testing.expectEqual(@as(u32, 154), type_info.minimal_size);
    try std.testing.expectEqual(@as(u8, xtypes.EK_COMPLETE), type_info.complete.hash.kind);
}

test "fuzz: random SEDP payloads do not panic" {
    var prng = std.Random.DefaultPrng.init(0x7f4a7c15);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    var iter: usize = 0;
    while (iter < 5000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 4, buf.len);
        random.bytes(buf[0..len]);
        buf[0] = 0;
        buf[1] = 3; // PL_CDR_LE
        buf[2] = 0;
        buf[3] = 0;
        _ = parseEndpointData(buf[0..len]) catch {};
    }
}

test "SEDP FastDDS default publication carries LC5 TypeInformation and implicit reliability" {
    const payload = @embedFile("testdata/fastdds_profile_publication.bin");
    const parsed = try parseEndpointData(payload);
    try std.testing.expectEqualStrings("ddsz/profile", parsed.topic_name);
    try std.testing.expectEqual(qos.ReliabilityKind.reliable, parsed.reliability);
    try std.testing.expect(!parsed.has_reliability);
    const info = xtypes.parseTypeInformation(parsed.type_information).?;
    const minimal = @embedFile("../dds/xtypes/testdata/fastdds_profile/ProfileSample.minimal.bin");
    try std.testing.expectEqualSlices(u8, &xtypes.typeHash(minimal), &info.minimal.hash.bytes);
}
