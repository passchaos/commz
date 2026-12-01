//! SPDP: Simple Participant Discovery Protocol (RTPS 2.5 section 8.5).
//!
//! A participant periodically multicasts a DATA(p) sample on the metatraffic
//! multicast port. The payload is a ParameterList describing the participant's
//! GUID, lease duration, built-in endpoints and locators.

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("../rtps/types.zig");
const parameter = @import("../rtps/parameter.zig");
const property = @import("../dds/property.zig");

/// `PID_PARTICIPANT_SECURITY_INFO` payload (DDS-Security 1.1 §7.2.1).
pub const ParticipantSecurityInfo = struct {
    security_attributes: u32 = 0,
    plugin_security_attributes: u32 = 0,

    pub const is_valid: u32 = 1 << 31;
    pub const rtps_protected: u32 = 1 << 0;
    pub const discovery_protected: u32 = 1 << 1;
    pub const liveliness_protected: u32 = 1 << 2;

    pub const plugin_rtps_encrypted: u32 = 1 << 0;
    pub const plugin_discovery_encrypted: u32 = 1 << 1;
    pub const plugin_liveliness_encrypted: u32 = 1 << 2;
    pub const plugin_rtps_authenticated: u32 = 1 << 3;
    pub const plugin_discovery_authenticated: u32 = 1 << 4;
    pub const plugin_liveliness_authenticated: u32 = 1 << 5;

    pub fn rtpsProtected(self: ParticipantSecurityInfo) bool {
        return (self.security_attributes & is_valid) != 0 and
            (self.security_attributes & rtps_protected) != 0;
    }
};

pub const max_extra_locators: usize = 8;

pub const ParticipantInfo = struct {
    guid_prefix: types.GuidPrefix,
    lease_duration: types.Duration = types.Duration.fromMillis(10_000),
    builtin_endpoints: u32 = parameter.DEFAULT_BUILTIN_ENDPOINTS,
    metatraffic_unicast: ?types.Locator = null,
    /// Additional metatraffic unicast locators for the participant's other
    /// IPv4 interfaces. Null entries terminate the list.
    metatraffic_unicast_extra: [max_extra_locators]?types.Locator = .{null} ** max_extra_locators,
    metatraffic_unicast_v6: ?types.Locator = null,
    metatraffic_unicast_tcp: ?types.Locator = null,
    metatraffic_multicast: ?types.Locator = null,
    metatraffic_multicast_v6: ?types.Locator = null,
    default_unicast: ?types.Locator = null,
    /// Additional default unicast locators for the participant's other IPv4
    /// interfaces. Null entries terminate the list.
    default_unicast_extra: [max_extra_locators]?types.Locator = .{null} ** max_extra_locators,
    default_unicast_v6: ?types.Locator = null,
    default_unicast_tcp: ?types.Locator = null,
    default_multicast: ?types.Locator = null,
    default_multicast_v6: ?types.Locator = null,
    name: []const u8 = "",
    domain_id: u32 = 0,
    /// Domain tag announced in SPDP (empty when the participant has none).
    domain_tag: []const u8 = "",
    user_data: []const u8 = "",
    /// Participant PropertyQosPolicy announced in SPDP.
    properties: property.Set = .{},
    /// Serialized DDS-Security IdentityToken DataHolder (PID 0x1001).
    identity_token: []const u8 = "",
    /// Serialized PermissionsToken DataHolder (PID 0x1002).
    permissions_token: []const u8 = "",
    security_info: ?ParticipantSecurityInfo = null,
    protocol_version: [2]u8 = types.PROTOCOL_VERSION,
    vendor_id: [2]u8 = types.VENDOR_ID,
};

pub const ParsedParticipant = struct {
    guid_prefix: types.GuidPrefix = .{},
    lease_duration: types.Duration = types.Duration.fromMillis(10_000),
    builtin_endpoints: u32 = 0,
    metatraffic_unicast: ?types.Locator = null,
    /// Every IPv4 metatraffic unicast locator in announcement order.
    metatraffic_unicast_all: [max_extra_locators]types.Locator = undefined,
    metatraffic_unicast_all_count: usize = 0,
    metatraffic_unicast_v6: ?types.Locator = null,
    metatraffic_unicast_tcp: ?types.Locator = null,
    metatraffic_multicast: ?types.Locator = null,
    metatraffic_multicast_v6: ?types.Locator = null,
    default_unicast: ?types.Locator = null,
    /// Every IPv4 default unicast locator in announcement order.
    default_unicast_all: [max_extra_locators]types.Locator = undefined,
    default_unicast_all_count: usize = 0,
    default_unicast_v6: ?types.Locator = null,
    default_unicast_tcp: ?types.Locator = null,
    default_multicast: ?types.Locator = null,
    default_multicast_v6: ?types.Locator = null,
    name: []const u8 = "",
    user_data: []const u8 = "",
    /// Serialized PropertyQosPolicy; borrows from the payload.
    properties_raw: []const u8 = "",
    protocol_version: [2]u8 = types.PROTOCOL_VERSION,
    vendor_id: [2]u8 = types.VENDOR_ID,
    domain_id: u32 = 0,
    /// Domain tag; borrows from the payload.
    domain_tag: []const u8 = "",
    has_participant_guid: bool = false,
    has_lease: bool = false,
    has_builtin_endpoints: bool = false,
    has_domain_id: bool = false,
    has_domain_tag: bool = false,
    /// An unrecognized PID carried PID_UNRECOGNIZED_INCOMPATIBLE_FLAG; the
    /// participant data must be discarded (RTPS 2.5 §9.6.4.11).
    has_incompatible_param: bool = false,
    /// Slices borrow from the parsed payload.
    identity_token: []const u8 = "",
    permissions_token: []const u8 = "",
    has_identity_token: bool = false,
    security_info: ParticipantSecurityInfo = .{},
    has_security_info: bool = false,
};

/// Serialize a complete DATA(p) payload (encapsulation header + ParameterList).
pub fn writeParticipantData(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    info: ParticipantInfo,
) cdr.Error!void {
    // Discovery payloads use PL_CDR (parameter-list CDR), not plain CDR.
    _ = try cdr.beginEncapsulated(gpa, buf, .pl_cdr_le);
    var pb = parameter.Builder.init(gpa, buf, .little);
    try pb.addRaw(parameter.PID_PROTOCOL_VERSION, &.{
        info.protocol_version[0], info.protocol_version[1], 0, 0,
    });
    try pb.addRaw(parameter.PID_VENDOR_ID, &.{ info.vendor_id[0], info.vendor_id[1], 0, 0 });
    try pb.addU32(parameter.PID_DOMAIN_ID, info.domain_id);
    if (info.domain_tag.len != 0) {
        try pb.addString(parameter.PID_DOMAIN_TAG, info.domain_tag);
    }
    try pb.addGuid(
        parameter.PID_PARTICIPANT_GUID,
        types.Guid.init(info.guid_prefix, types.EntityId.participant),
    );
    try pb.addDuration(parameter.PID_PARTICIPANT_LEASE_DURATION, info.lease_duration);
    try pb.addU32(parameter.PID_PARTICIPANT_BUILTIN_ENDPOINTS, info.builtin_endpoints);
    try pb.addU32(parameter.PID_BUILTIN_ENDPOINT_SET, info.builtin_endpoints);
    if (info.metatraffic_unicast) |locator| {
        try pb.addLocator(parameter.PID_METATRAFFIC_UNICAST_LOCATOR, locator);
    }
    for (info.metatraffic_unicast_extra) |maybe_locator| {
        const locator = maybe_locator orelse break;
        try pb.addLocator(parameter.PID_METATRAFFIC_UNICAST_LOCATOR, locator);
    }
    if (info.metatraffic_unicast_v6) |locator| {
        try pb.addLocator(parameter.PID_METATRAFFIC_UNICAST_LOCATOR, locator);
    }
    if (info.metatraffic_unicast_tcp) |locator| {
        try pb.addLocator(parameter.PID_METATRAFFIC_UNICAST_LOCATOR, locator);
    }
    if (info.metatraffic_multicast) |locator| {
        try pb.addLocator(parameter.PID_METATRAFFIC_MULTICAST_LOCATOR, locator);
    }
    if (info.metatraffic_multicast_v6) |locator| {
        try pb.addLocator(parameter.PID_METATRAFFIC_MULTICAST_LOCATOR, locator);
    }
    if (info.default_unicast) |locator| {
        try pb.addLocator(parameter.PID_DEFAULT_UNICAST_LOCATOR, locator);
    }
    for (info.default_unicast_extra) |maybe_locator| {
        const locator = maybe_locator orelse break;
        try pb.addLocator(parameter.PID_DEFAULT_UNICAST_LOCATOR, locator);
    }
    if (info.default_unicast_v6) |locator| {
        try pb.addLocator(parameter.PID_DEFAULT_UNICAST_LOCATOR, locator);
    }
    if (info.default_unicast_tcp) |locator| {
        try pb.addLocator(parameter.PID_DEFAULT_UNICAST_LOCATOR, locator);
    }
    if (info.default_multicast) |locator| {
        try pb.addLocator(parameter.PID_DEFAULT_MULTICAST_LOCATOR, locator);
    }
    if (info.default_multicast_v6) |locator| {
        try pb.addLocator(parameter.PID_DEFAULT_MULTICAST_LOCATOR, locator);
    }
    if (info.name.len != 0) try pb.addString(parameter.PID_ENTITY_NAME, info.name);
    if (info.user_data.len != 0) try pb.addSequenceU8(parameter.PID_USER_DATA, info.user_data);
    if (!info.properties.isEmpty()) {
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(gpa);
        try property.encode(gpa, &encoded, info.properties, .little);
        try pb.addRaw(parameter.PID_PROPERTY_LIST, encoded.items);
    }
    if (info.identity_token.len != 0) try pb.addRaw(parameter.PID_IDENTITY_TOKEN, info.identity_token);
    if (info.permissions_token.len != 0) try pb.addRaw(parameter.PID_PERMISSIONS_TOKEN, info.permissions_token);
    if (info.security_info) |sec| {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], sec.security_attributes, .little);
        std.mem.writeInt(u32, bytes[4..8], sec.plugin_security_attributes, .little);
        try pb.addRaw(parameter.PID_PARTICIPANT_SECURITY_INFO, &bytes);
    }
    try pb.addSentinel();
}

/// Parse a DATA(p) payload. The returned name slice borrows from `payload`.
pub fn parseParticipantData(payload: []const u8) cdr.Error!ParsedParticipant {
    const hdr = try cdr.parseEncapsulation(payload);
    if (payload.len < cdr.ENCAPSULATION_SIZE) return error.EndOfBuffer;
    const endian = hdr.representation.endian();
    const body = payload[cdr.ENCAPSULATION_SIZE..];
    var out = ParsedParticipant{};
    var it = parameter.Iterator{ .data = body, .endian = endian };
    while (try it.next()) |param| {
        switch (param.id) {
            parameter.PID_PROTOCOL_VERSION => {
                if (param.value.len >= 2) out.protocol_version = .{ param.value[0], param.value[1] };
            },
            parameter.PID_VENDOR_ID => {
                if (param.value.len >= 2) out.vendor_id = .{ param.value[0], param.value[1] };
            },
            parameter.PID_DOMAIN_ID => {
                out.domain_id = try parameter.readU32(param.value, endian);
                out.has_domain_id = true;
            },
            parameter.PID_DOMAIN_TAG => {
                out.domain_tag = try parameter.readString(param.value, endian);
                out.has_domain_tag = true;
            },
            parameter.PID_PARTICIPANT_GUID => {
                const guid = try parameter.readGuid(param.value, endian);
                out.guid_prefix = guid.prefix;
                out.has_participant_guid = true;
            },
            parameter.PID_PARTICIPANT_LEASE_DURATION => {
                out.lease_duration = try parameter.readDuration(param.value, endian);
                out.has_lease = true;
            },
            parameter.PID_PARTICIPANT_BUILTIN_ENDPOINTS, parameter.PID_BUILTIN_ENDPOINT_SET => {
                out.builtin_endpoints = try parameter.readU32(param.value, endian);
                out.has_builtin_endpoints = true;
            },
            parameter.PID_METATRAFFIC_UNICAST_LOCATOR => {
                const locator = try parameter.readLocator(param.value, endian);
                if (locator.kind == types.Locator.kind_udp_v4) {
                    out.metatraffic_unicast = locator;
                    if (out.metatraffic_unicast_all_count < out.metatraffic_unicast_all.len) {
                        out.metatraffic_unicast_all[out.metatraffic_unicast_all_count] = locator;
                        out.metatraffic_unicast_all_count += 1;
                    }
                } else if (locator.kind == types.Locator.kind_udp_v6) {
                    out.metatraffic_unicast_v6 = locator;
                } else if (locator.kind == types.Locator.kind_tcp_v4) {
                    out.metatraffic_unicast_tcp = locator;
                }
            },
            parameter.PID_METATRAFFIC_MULTICAST_LOCATOR => {
                const locator = try parameter.readLocator(param.value, endian);
                if (locator.kind == types.Locator.kind_udp_v4) {
                    out.metatraffic_multicast = locator;
                } else if (locator.kind == types.Locator.kind_udp_v6) {
                    out.metatraffic_multicast_v6 = locator;
                }
            },
            parameter.PID_DEFAULT_UNICAST_LOCATOR => {
                const locator = try parameter.readLocator(param.value, endian);
                if (locator.kind == types.Locator.kind_udp_v4) {
                    out.default_unicast = locator;
                    if (out.default_unicast_all_count < out.default_unicast_all.len) {
                        out.default_unicast_all[out.default_unicast_all_count] = locator;
                        out.default_unicast_all_count += 1;
                    }
                } else if (locator.kind == types.Locator.kind_udp_v6) {
                    out.default_unicast_v6 = locator;
                } else if (locator.kind == types.Locator.kind_tcp_v4) {
                    out.default_unicast_tcp = locator;
                }
            },
            parameter.PID_DEFAULT_MULTICAST_LOCATOR => {
                const locator = try parameter.readLocator(param.value, endian);
                if (locator.kind == types.Locator.kind_udp_v4) {
                    out.default_multicast = locator;
                } else if (locator.kind == types.Locator.kind_udp_v6) {
                    out.default_multicast_v6 = locator;
                }
            },
            parameter.PID_ENTITY_NAME => {
                out.name = try parameter.readString(param.value, endian);
            },
            parameter.PID_USER_DATA => {
                out.user_data = parameter.readSequenceU8(param.value, endian) catch "";
            },
            parameter.PID_PROPERTY_LIST => {
                out.properties_raw = param.value;
            },
            parameter.PID_PARTICIPANT_SECURITY_INFO => {
                if (param.value.len >= 8) {
                    out.security_info = .{
                        .security_attributes = try parameter.readU32(param.value[0..4], endian),
                        .plugin_security_attributes = try parameter.readU32(param.value[4..8], endian),
                    };
                    out.has_security_info = true;
                }
            },
            parameter.PID_IDENTITY_TOKEN => {
                out.identity_token = param.value;
                out.has_identity_token = true;
            },
            parameter.PID_PERMISSIONS_TOKEN => {
                out.permissions_token = param.value;
            },
            else => {
                // RTPS 2.5 §9.6.4.11: an unrecognized PID with the
                // incompatible flag makes the whole ParameterList unusable.
                if ((param.id & parameter.PID_UNRECOGNIZED_INCOMPATIBLE_FLAG) != 0) {
                    out.has_incompatible_param = true;
                }
            },
        }
    }
    return out;
}

/// Returns true when an inline QoS ParameterList marks the participant as
/// disposed or unregistered (PID_STATUS_INFO bits 0/1).
pub fn parseDispose(inline_qos: ?[]const u8, endian: types.Endian) cdr.Error!bool {
    const qos = inline_qos orelse return false;
    const status = try parameter.find(qos, endian, parameter.PID_STATUS_INFO) orelse return false;
    return (parameter.readStatusInfo(status) & 0x00000003) != 0;
}

test "SPDP participant data round trip" {
    const info = ParticipantInfo{
        .guid_prefix = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } },
        .lease_duration = types.Duration.fromMillis(5000),
        .builtin_endpoints = parameter.DEFAULT_BUILTIN_ENDPOINTS,
        .metatraffic_unicast = types.Locator.udpV4(.{ 10, 0, 0, 5 }, 7410),
        .metatraffic_unicast_tcp = types.Locator.tcpV4(.{ 10, 0, 0, 5 }, 7510),
        .metatraffic_multicast = types.Locator.udpV4(.{ 239, 255, 0, 1 }, 7400),
        .metatraffic_multicast_v6 = types.Locator.udpV6(.{
            0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0xef, 0xff, 0, 1,
        }, 7400),
        .default_unicast = types.Locator.udpV4(.{ 10, 0, 0, 5 }, 7411),
        .default_unicast_tcp = types.Locator.tcpV4(.{ 10, 0, 0, 5 }, 7510),
        .name = "ddsz-test",
        .domain_tag = "alpha",
        .user_data = &.{ 0xde, 0xad, 0xbe, 0xef },
        .properties = .{
            .properties = &.{.{ .name = "ddsz.participant", .value = "enabled" }},
        },
        // Parameter values are padded to 4 bytes; use aligned fixtures.
        .identity_token = &.{ 0x00, 0x00, 0x00, 0x05, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x00, 0x00, 0x00 },
        .permissions_token = &.{ 0x10, 0x20, 0x30, 0x40 },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try writeParticipantData(std.testing.allocator, &buf, info);

    const parsed = try parseParticipantData(buf.items);
    try std.testing.expect(parsed.has_participant_guid);
    try std.testing.expect(parsed.has_lease);
    try std.testing.expect(parsed.has_builtin_endpoints);
    try std.testing.expect(parsed.guid_prefix.eql(info.guid_prefix));
    try std.testing.expectEqual(@as(i32, 5), parsed.lease_duration.seconds);
    try std.testing.expectEqual(parameter.DEFAULT_BUILTIN_ENDPOINTS, parsed.builtin_endpoints);
    try std.testing.expect(parsed.metatraffic_unicast.?.eql(info.metatraffic_unicast.?));
    try std.testing.expect(parsed.metatraffic_unicast_tcp.?.eql(info.metatraffic_unicast_tcp.?));
    try std.testing.expect(parsed.metatraffic_multicast.?.eql(info.metatraffic_multicast.?));
    try std.testing.expect(parsed.metatraffic_multicast_v6.?.eql(info.metatraffic_multicast_v6.?));
    try std.testing.expect(parsed.default_unicast.?.eql(info.default_unicast.?));
    try std.testing.expect(parsed.default_unicast_tcp.?.eql(info.default_unicast_tcp.?));
    try std.testing.expectEqualStrings("ddsz-test", parsed.name);
    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, parsed.user_data);
    try std.testing.expect(parsed.has_identity_token);
    try std.testing.expectEqualSlices(u8, info.identity_token, parsed.identity_token);
    try std.testing.expectEqualSlices(u8, info.permissions_token, parsed.permissions_token);
    try std.testing.expect(parsed.has_domain_tag);
    try std.testing.expectEqualStrings("alpha", parsed.domain_tag);
    try std.testing.expect(!parsed.has_incompatible_param);
    try std.testing.expectEqualSlices(u8, &types.VENDOR_ID, &parsed.vendor_id);
    try std.testing.expect(parsed.properties_raw.len != 0);
    var properties = try property.decode(std.testing.allocator, parsed.properties_raw, .little);
    defer properties.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("enabled", properties.find("ddsz.participant").?);
}

test "SPDP advertises every IPv4 unicast locator" {
    var meta_extra = [_]?types.Locator{null} ** max_extra_locators;
    var user_extra = [_]?types.Locator{null} ** max_extra_locators;
    meta_extra[0] = types.Locator.udpV4(.{ 192, 168, 55, 1 }, 7410);
    meta_extra[1] = types.Locator.udpV4(.{ 10, 1, 0, 9 }, 7410);
    user_extra[0] = types.Locator.udpV4(.{ 192, 168, 55, 1 }, 7411);
    user_extra[1] = types.Locator.udpV4(.{ 10, 1, 0, 9 }, 7411);
    const info = ParticipantInfo{
        .guid_prefix = .{ .bytes = .{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2 } },
        .metatraffic_unicast = types.Locator.udpV4(.{ 192, 168, 212, 103 }, 7410),
        .metatraffic_unicast_extra = meta_extra,
        .default_unicast = types.Locator.udpV4(.{ 192, 168, 212, 103 }, 7411),
        .default_unicast_extra = user_extra,
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try writeParticipantData(std.testing.allocator, &buf, info);

    const parsed = try parseParticipantData(buf.items);
    try std.testing.expectEqual(@as(usize, 3), parsed.metatraffic_unicast_all_count);
    try std.testing.expect(parsed.metatraffic_unicast_all[0].eql(info.metatraffic_unicast.?));
    try std.testing.expect(parsed.metatraffic_unicast_all[1].eql(meta_extra[0].?));
    try std.testing.expect(parsed.metatraffic_unicast_all[2].eql(meta_extra[1].?));
    try std.testing.expectEqual(@as(usize, 3), parsed.default_unicast_all_count);
    try std.testing.expect(parsed.default_unicast_all[0].eql(info.default_unicast.?));
    try std.testing.expect(parsed.default_unicast_all[1].eql(user_extra[0].?));
    try std.testing.expect(parsed.default_unicast_all[2].eql(user_extra[1].?));
    // The single-value fields keep the last announced locator.
    try std.testing.expect(parsed.metatraffic_unicast.?.eql(meta_extra[1].?));
    try std.testing.expect(parsed.default_unicast.?.eql(user_extra[1].?));
}

test "SPDP flags unrecognized incompatible parameters" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    _ = try cdr.beginEncapsulated(std.testing.allocator, &buf, .pl_cdr_le);
    var pb = parameter.Builder.init(std.testing.allocator, &buf, .little);
    // 0x4015 is reserved and carries the incompatible flag.
    try pb.addRaw(0x4015, &.{ 1, 2, 3, 4 });
    try pb.addSentinel();
    const incompatible = try parseParticipantData(buf.items);
    try std.testing.expect(incompatible.has_incompatible_param);

    buf.clearRetainingCapacity();
    _ = try cdr.beginEncapsulated(std.testing.allocator, &buf, .pl_cdr_le);
    // 0x0036 is unrecognized but has no incompatible flag: ignore it, and a
    // recognized PID in the 0x4000 range (domain tag) is not incompatible.
    try pb.addRaw(0x0036, &.{ 1, 2, 3, 4 });
    try pb.addString(parameter.PID_DOMAIN_TAG, "alpha");
    try pb.addSentinel();
    const compatible = try parseParticipantData(buf.items);
    try std.testing.expect(!compatible.has_incompatible_param);
    try std.testing.expectEqualStrings("alpha", compatible.domain_tag);
}

test "SPDP dispose inline QoS" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var pb = parameter.Builder.init(std.testing.allocator, &buf, .little);
    try pb.addRaw(parameter.PID_STATUS_INFO, &parameter.statusInfoBytes(1));
    try pb.addSentinel();
    try std.testing.expect(try parseDispose(buf.items, .little));

    buf.clearRetainingCapacity();
    try pb.addRaw(parameter.PID_STATUS_INFO, &parameter.statusInfoBytes(0));
    try pb.addSentinel();
    try std.testing.expect(!try parseDispose(buf.items, .little));
}

test "fuzz: random SPDP payloads do not panic" {
    var prng = std.Random.DefaultPrng.init(0x51ed270b);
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
        _ = parseParticipantData(buf[0..len]) catch {};
    }
}
