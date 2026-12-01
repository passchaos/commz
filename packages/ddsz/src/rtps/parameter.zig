//! RTPS ParameterList codec (RTPS 2.5 section 9.4.2.11).
//!
//! A ParameterList is a sequence of {id: u16, length: u16, value[length]}
//! entries padded to 4 bytes and terminated by PID_SENTINEL. Parameter values
//! are independent CDR streams: alignment restarts at each value.

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("types.zig");

pub const Endian = types.Endian;

pub const PID_PAD: u16 = 0x0000;
pub const PID_SENTINEL: u16 = 0x0001;
pub const PID_PARTICIPANT_LEASE_DURATION: u16 = 0x0002;
pub const PID_TIME_BASED_FILTER: u16 = 0x0004;
pub const PID_TOPIC_NAME: u16 = 0x0005;
pub const PID_OWNERSHIP_STRENGTH: u16 = 0x0006;
pub const PID_TYPE_NAME: u16 = 0x0007;
pub const PID_METATRAFFIC_MULTICAST_IPADDRESS: u16 = 0x000b;
pub const PID_DEFAULT_UNICAST_IPADDRESS: u16 = 0x000c;
pub const PID_METATRAFFIC_UNICAST_PORT: u16 = 0x000d;
pub const PID_DOMAIN_ID: u16 = 0x000f;
pub const PID_DEFAULT_UNICAST_PORT: u16 = 0x000e;
pub const PID_MULTICAST_IPADDRESS: u16 = 0x0011;
pub const PID_PROTOCOL_VERSION: u16 = 0x0015;
pub const PID_VENDOR_ID: u16 = 0x0016;
pub const PID_RELIABILITY: u16 = 0x001a;
pub const PID_LIVELINESS: u16 = 0x001b;
pub const PID_DURABILITY: u16 = 0x001d;
pub const PID_DURABILITY_SERVICE: u16 = 0x001e;
pub const PID_OWNERSHIP: u16 = 0x001f;
pub const PID_PRESENTATION: u16 = 0x0021;
pub const PID_DEADLINE: u16 = 0x0023;
pub const PID_DESTINATION_ORDER: u16 = 0x0025;
pub const PID_LATENCY_BUDGET: u16 = 0x0027;
pub const PID_PARTITION: u16 = 0x0029;
pub const PID_LIFESPAN: u16 = 0x002b;
pub const PID_USER_DATA: u16 = 0x002c;
pub const PID_GROUP_DATA: u16 = 0x002d;
pub const PID_TOPIC_DATA: u16 = 0x002e;
pub const PID_UNICAST_LOCATOR: u16 = 0x002f;
pub const PID_MULTICAST_LOCATOR: u16 = 0x0030;
pub const PID_DEFAULT_UNICAST_LOCATOR: u16 = 0x0031;
pub const PID_METATRAFFIC_UNICAST_LOCATOR: u16 = 0x0032;
pub const PID_METATRAFFIC_MULTICAST_LOCATOR: u16 = 0x0033;
pub const PID_PARTICIPANT_MANUAL_LIVELINESS_COUNT: u16 = 0x0034;
pub const PID_CONTENT_FILTER_PROPERTY: u16 = 0x0035;
/// Inline QoS: content-filter results for registered reader filters.
pub const PID_CONTENT_FILTER_INFO: u16 = 0x0055;
pub const PID_HISTORY: u16 = 0x0040;
pub const PID_RESOURCE_LIMITS: u16 = 0x0041;
pub const PID_EXPECTS_INLINE_QOS: u16 = 0x0043;
pub const PID_PARTICIPANT_BUILTIN_ENDPOINTS: u16 = 0x0044;
pub const PID_METATRAFFIC_UNICAST_IPADDRESS: u16 = 0x0045;
pub const PID_METATRAFFIC_MULTICAST_PORT: u16 = 0x0046;
pub const PID_DEFAULT_MULTICAST_LOCATOR: u16 = 0x0048;
pub const PID_TRANSPORT_PRIO: u16 = 0x0049;
pub const PID_PARTICIPANT_GUID: u16 = 0x0050;
pub const PID_GROUP_GUID: u16 = 0x0052;
pub const PID_GROUP_ENTITYID: u16 = 0x0053;
pub const PID_BUILTIN_ENDPOINT_SET: u16 = 0x0058;
pub const PID_PROPERTY_LIST: u16 = 0x0059;
pub const PID_ENDPOINT_GUID: u16 = 0x005a;
pub const PID_TYPE_MAX_SIZE_SERIALIZED: u16 = 0x0060;
pub const PID_ENTITY_NAME: u16 = 0x0062;
pub const PID_KEY_HASH: u16 = 0x0070;
pub const PID_STATUS_INFO: u16 = 0x0071;

/// PID_STATUS_INFO value: three reserved octets followed by the status octet
/// (DDSI-RTPS 2.5 §9.6.4.1). FastDDS and CycloneDDS read only the fourth
/// octet, so the status must not be written as a little-endian u32.
pub fn statusInfoBytes(status: u32) [4]u8 {
    return .{ 0, 0, 0, @intCast(status & 0xff) };
}

pub fn readStatusInfo(value: []const u8) u32 {
    if (value.len < 4) return 0;
    return value[3];
}
pub const PID_DATA_REPRESENTATION: u16 = 0x0073;
pub const PID_TYPE_CONSISTENCY_ENFORCEMENT: u16 = 0x0074;
pub const PID_TYPE_INFORMATION: u16 = 0x0075;
pub const PID_BUILTIN_ENDPOINT_QOS: u16 = 0x0077;
pub const PID_SERVICE_INSTANCE_NAME: u16 = 0x0080;
pub const PID_RELATED_ENTITY_GUID: u16 = 0x0081;
/// DDS-Security SPDP parameters (DDS-Security 1.1 §9.5.2.2.1).
pub const PID_IDENTITY_TOKEN: u16 = 0x1001;
pub const PID_PERMISSIONS_TOKEN: u16 = 0x1002;
pub const PID_DATA_TAGS: u16 = 0x1003;
pub const PID_ENDPOINT_SECURITY_INFO: u16 = 0x1004;
pub const PID_PARTICIPANT_SECURITY_INFO: u16 = 0x1005;
pub const PID_IDENTITY_STATUS_TOKEN: u16 = 0x1006;
pub const PID_TOPIC_ALIASES: u16 = 0x0082;
pub const PID_RELATED_SAMPLE_IDENTITY: u16 = 0x0083;
/// RTPS 2.5 §9.6.4.11: a PID carrying this flag must be treated as
/// incompatible when the receiver does not recognize the PID.
pub const PID_UNRECOGNIZED_INCOMPATIBLE_FLAG: u16 = 0x4000;
/// DDSI-RTPS 2.5 §9.6.2.2.3 domain tag. Participants only discover each
/// other when their tags are equal (the empty tag is a value, not a wildcard).
pub const PID_DOMAIN_TAG: u16 = 0x4014;
/// DDS TransportPriorityQosPolicy (Topic/DataWriter QoS).
pub const PID_TRANSPORT_PRIORITY: u16 = 0x0049;
/// Legacy FastDDS/RTI PID for the same value. FastDDS 2.6 sends both and
/// recognizes both, so ddsz mirrors that for request/reply interop.
pub const PID_RELATED_SAMPLE_IDENTITY_CUSTOM: u16 = 0x800f;
/// RTPS 2.4 / FastDDS reader QoS: the reader suppresses positive ACKs.
pub const PID_DISABLE_POSITIVE_ACKS: u16 = 0x8005;

/// BuiltinEndpointSet_t bits (RTPS 2.5 Table 9.4).
pub const BUILTIN_ENDPOINT_PARTICIPANT_ANNOUNCER: u32 = 0x00000001;
pub const BUILTIN_ENDPOINT_PARTICIPANT_DETECTOR: u32 = 0x00000002;
pub const BUILTIN_ENDPOINT_PUBLICATION_ANNOUNCER: u32 = 0x00000004;
pub const BUILTIN_ENDPOINT_PUBLICATION_DETECTOR: u32 = 0x00000008;
pub const BUILTIN_ENDPOINT_SUBSCRIPTION_ANNOUNCER: u32 = 0x00000010;
pub const BUILTIN_ENDPOINT_SUBSCRIPTION_DETECTOR: u32 = 0x00000020;
// Bits 6-9 are reserved for the deprecated ParticipantProxy/ParticipantState
// endpoints. Participant message endpoints live at bits 10-11 and the
// TypeLookup service at bits 12-15 (RTPS 2.5 Table 9.4, matching CycloneDDS
// and FastDDS).
pub const BUILTIN_ENDPOINT_PARTICIPANT_MESSAGE_DATA_WRITER: u32 = 0x00000400;
pub const BUILTIN_ENDPOINT_PARTICIPANT_MESSAGE_DATA_READER: u32 = 0x00000800;
pub const BUILTIN_ENDPOINT_TL_SVC_REQUEST_DATA_WRITER: u32 = 0x00001000;
pub const BUILTIN_ENDPOINT_TL_SVC_REQUEST_DATA_READER: u32 = 0x00002000;
pub const BUILTIN_ENDPOINT_TL_SVC_REPLY_DATA_WRITER: u32 = 0x00004000;
pub const BUILTIN_ENDPOINT_TL_SVC_REPLY_DATA_READER: u32 = 0x00008000;
pub const BUILTIN_ENDPOINT_TOPICS_ANNOUNCER: u32 = 0x10000000;
pub const BUILTIN_ENDPOINT_TOPICS_DETECTOR: u32 = 0x20000000;
/// DDS-Security builtin endpoint extensions (bits 16-27).
pub const BUILTIN_ENDPOINT_PUBLICATION_MESSAGE_SECURE_ANNOUNCER: u32 = 0x00010000;
pub const BUILTIN_ENDPOINT_PUBLICATION_MESSAGE_SECURE_DETECTOR: u32 = 0x00020000;
pub const BUILTIN_ENDPOINT_SUBSCRIPTION_MESSAGE_SECURE_ANNOUNCER: u32 = 0x00040000;
pub const BUILTIN_ENDPOINT_SUBSCRIPTION_MESSAGE_SECURE_DETECTOR: u32 = 0x00080000;
pub const BUILTIN_ENDPOINT_PARTICIPANT_MESSAGE_SECURE_ANNOUNCER: u32 = 0x00100000;
pub const BUILTIN_ENDPOINT_PARTICIPANT_MESSAGE_SECURE_DETECTOR: u32 = 0x00200000;
pub const BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_ANNOUNCER: u32 = 0x00400000;
pub const BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_DETECTOR: u32 = 0x00800000;
pub const BUILTIN_ENDPOINT_PARTICIPANT_VOLATILE_SECURE_ANNOUNCER: u32 = 0x01000000;
pub const BUILTIN_ENDPOINT_PARTICIPANT_VOLATILE_SECURE_DETECTOR: u32 = 0x02000000;
pub const DISC_BUILTIN_ENDPOINT_PARTICIPANT_SECURE_ANNOUNCER: u32 = 0x04000000;
pub const DISC_BUILTIN_ENDPOINT_PARTICIPANT_SECURE_DETECTOR: u32 = 0x08000000;
/// All security extension bits advertised by a secure participant.
pub const SECURITY_BUILTIN_ENDPOINTS: u32 = BUILTIN_ENDPOINT_PUBLICATION_MESSAGE_SECURE_ANNOUNCER |
    BUILTIN_ENDPOINT_PUBLICATION_MESSAGE_SECURE_DETECTOR |
    BUILTIN_ENDPOINT_SUBSCRIPTION_MESSAGE_SECURE_ANNOUNCER |
    BUILTIN_ENDPOINT_SUBSCRIPTION_MESSAGE_SECURE_DETECTOR |
    BUILTIN_ENDPOINT_PARTICIPANT_MESSAGE_SECURE_ANNOUNCER |
    BUILTIN_ENDPOINT_PARTICIPANT_MESSAGE_SECURE_DETECTOR |
    BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_ANNOUNCER |
    BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_DETECTOR |
    BUILTIN_ENDPOINT_PARTICIPANT_VOLATILE_SECURE_ANNOUNCER |
    BUILTIN_ENDPOINT_PARTICIPANT_VOLATILE_SECURE_DETECTOR |
    DISC_BUILTIN_ENDPOINT_PARTICIPANT_SECURE_ANNOUNCER |
    DISC_BUILTIN_ENDPOINT_PARTICIPANT_SECURE_DETECTOR;

/// What a plain DDS participant with publication and subscription discovery
/// announces. Matches CycloneDDS/FastDDS defaults for the non-secure case.
pub const DEFAULT_BUILTIN_ENDPOINTS: u32 = BUILTIN_ENDPOINT_PARTICIPANT_ANNOUNCER |
    BUILTIN_ENDPOINT_PARTICIPANT_DETECTOR |
    BUILTIN_ENDPOINT_PUBLICATION_ANNOUNCER |
    BUILTIN_ENDPOINT_PUBLICATION_DETECTOR |
    BUILTIN_ENDPOINT_SUBSCRIPTION_ANNOUNCER |
    BUILTIN_ENDPOINT_SUBSCRIPTION_DETECTOR |
    BUILTIN_ENDPOINT_PARTICIPANT_MESSAGE_DATA_WRITER |
    BUILTIN_ENDPOINT_PARTICIPANT_MESSAGE_DATA_READER |
    // XTypes type discovery: serve getTypes requests, request peer type
    // objects and accept the replies.
    BUILTIN_ENDPOINT_TL_SVC_REQUEST_DATA_WRITER |
    BUILTIN_ENDPOINT_TL_SVC_REQUEST_DATA_READER |
    BUILTIN_ENDPOINT_TL_SVC_REPLY_DATA_WRITER |
    BUILTIN_ENDPOINT_TL_SVC_REPLY_DATA_READER;

pub const Parameter = struct {
    id: u16,
    value: []const u8,
};

pub const Iterator = struct {
    data: []const u8,
    pos: usize = 0,
    endian: Endian,
    done: bool = false,

    pub fn next(self: *Iterator) cdr.Error!?Parameter {
        if (self.done) return null;
        if (self.pos + 4 > self.data.len) return error.EndOfBuffer;
        const id = std.mem.readInt(u16, self.data[self.pos..][0..2], self.endian);
        const len = std.mem.readInt(u16, self.data[self.pos + 2 ..][0..2], self.endian);
        self.pos += 4;
        if (id == PID_SENTINEL) {
            self.done = true;
            return null;
        }
        if (self.pos + len > self.data.len) return error.EndOfBuffer;
        const value = self.data[self.pos .. self.pos + len];
        self.pos += len;
        const padded = std.mem.alignForward(usize, self.pos, 4);
        if (padded > self.data.len) return error.EndOfBuffer;
        self.pos = padded;
        return .{ .id = id, .value = value };
    }
};

/// Return the byte offset just past the sentinel of a ParameterList.
pub fn findEnd(data: []const u8, endian: Endian) cdr.Error!usize {
    var it = Iterator{ .data = data, .endian = endian };
    while (try it.next()) |_| {}
    return it.pos;
}

/// Locate a parameter by id. Returns null when absent.
pub fn find(data: []const u8, endian: Endian, id: u16) cdr.Error!?[]const u8 {
    var it = Iterator{ .data = data, .endian = endian };
    while (try it.next()) |param| {
        if (param.id == id) return param.value;
    }
    return null;
}

pub const Builder = struct {
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    endian: Endian,

    pub fn init(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), endian: Endian) Builder {
        return .{ .gpa = gpa, .buf = buf, .endian = endian };
    }

    pub const Handle = struct { start: usize, value_start: usize };

    pub fn begin(self: *Builder, id: u16) cdr.Error!Handle {
        const start = self.buf.items.len;
        try self.buf.appendNTimes(self.gpa, 0, 4);
        std.mem.writeInt(u16, self.buf.items[start..][0..2], id, self.endian);
        return .{ .start = start, .value_start = start + 4 };
    }

    pub fn finish(self: *Builder, handle: Handle) cdr.Error!void {
        const value_len = self.buf.items.len - handle.value_start;
        const padded_len = std.mem.alignForward(usize, value_len, 4);
        if (padded_len > std.math.maxInt(u16)) return error.Overflow;
        try self.buf.appendNTimes(self.gpa, 0, padded_len - value_len);
        // DDSI 9.4.2.11: the length includes padding to a 4-octet boundary.
        // CycloneDDS enforces this strictly (length % 4 == 0).
        std.mem.writeInt(u16, self.buf.items[handle.start + 2 ..][0..2], @intCast(padded_len), self.endian);
    }

    /// Add a raw, already-encoded parameter value.
    pub fn addRaw(self: *Builder, id: u16, value: []const u8) cdr.Error!void {
        if (value.len > std.math.maxInt(u16)) return error.Overflow;
        const h = try self.begin(id);
        try self.buf.appendSlice(self.gpa, value);
        try self.finish(h);
    }

    pub fn addU8(self: *Builder, id: u16, value: u8) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeU8(value);
        try self.finish(h);
    }

    pub fn addBool(self: *Builder, id: u16, value: bool) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeBool(value);
        try self.finish(h);
    }

    pub fn addU32(self: *Builder, id: u16, value: u32) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeU32(value);
        try self.finish(h);
    }

    pub fn addI32(self: *Builder, id: u16, value: i32) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeI32(value);
        try self.finish(h);
    }

    pub fn addU64(self: *Builder, id: u16, value: u64) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeU64(value);
        try self.finish(h);
    }

    pub fn addString(self: *Builder, id: u16, value: []const u8) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeString(value);
        try self.finish(h);
    }

    pub fn addGuid(self: *Builder, id: u16, guid: types.Guid) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try guid.write(&enc);
        try self.finish(h);
    }

    pub fn addLocator(self: *Builder, id: u16, locator: types.Locator) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try locator.write(&enc);
        try self.finish(h);
    }

    pub fn addDuration(self: *Builder, id: u16, duration: types.Duration) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try duration.write(&enc);
        try self.finish(h);
    }

    pub fn addProtocolVersion(self: *Builder, major: u8, minor: u8) cdr.Error!void {
        try self.addRaw(PID_PROTOCOL_VERSION, &.{ major, minor });
    }

    pub fn addVendorId(self: *Builder, vendor: [2]u8) cdr.Error!void {
        try self.addRaw(PID_VENDOR_ID, &vendor);
    }

    pub fn addSequenceU16(self: *Builder, id: u16, values: []const u16) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.write(values);
        try self.finish(h);
    }

    /// CDR `sequence<octet>` value (USER_DATA, TOPIC_DATA, GROUP_DATA).
    pub fn addSequenceU8(self: *Builder, id: u16, values: []const u8) cdr.Error!void {
        const h = try self.begin(id);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.write(values);
        try self.finish(h);
    }

    pub fn addSentinel(self: *Builder) cdr.Error!void {
        try self.buf.appendNTimes(self.gpa, 0, 4);
        const start = self.buf.items.len - 4;
        std.mem.writeInt(u16, self.buf.items[start..][0..2], PID_SENTINEL, self.endian);
        std.mem.writeInt(u16, self.buf.items[start + 2 ..][0..2], 0, self.endian);
    }
};

// Typed readers. These all return borrowed slices/values.

pub fn readU32(value: []const u8, endian: Endian) cdr.Error!u32 {
    var dec = cdr.Decoder.init(value, endian);
    return dec.readU32();
}

pub fn readI32(value: []const u8, endian: Endian) cdr.Error!i32 {
    var dec = cdr.Decoder.init(value, endian);
    return dec.readI32();
}

pub fn readU64(value: []const u8, endian: Endian) cdr.Error!u64 {
    var dec = cdr.Decoder.init(value, endian);
    return dec.readU64();
}

pub fn readBool(value: []const u8, endian: Endian) cdr.Error!bool {
    var dec = cdr.Decoder.init(value, endian);
    return dec.readBool();
}

pub fn readString(value: []const u8, endian: Endian) cdr.Error![]const u8 {
    var dec = cdr.Decoder.init(value, endian);
    return dec.readString();
}

pub fn readGuid(value: []const u8, endian: Endian) cdr.Error!types.Guid {
    var dec = cdr.Decoder.init(value, endian);
    return types.Guid.read(&dec);
}

pub fn readLocator(value: []const u8, endian: Endian) cdr.Error!types.Locator {
    var dec = cdr.Decoder.init(value, endian);
    return types.Locator.read(&dec);
}

pub fn readDuration(value: []const u8, endian: Endian) cdr.Error!types.Duration {
    var dec = cdr.Decoder.init(value, endian);
    return types.Duration.read(&dec);
}

/// Read a CDR `sequence<octet>` value as a borrowed slice.
pub fn readSequenceU8(value: []const u8, endian: Endian) cdr.Error![]const u8 {
    var dec = cdr.Decoder.init(value, endian);
    try dec.padTo(4);
    const len = try dec.readU32();
    if (len > dec.remaining()) return error.EndOfBuffer;
    return dec.readRaw(len);
}

pub fn readSequenceU16(value: []const u8, endian: Endian) cdr.Error![]const u8 {
    var dec = cdr.Decoder.init(value, endian);
    try dec.padTo(4);
    const len = try dec.readU32();
    const bytes = len * 2;
    return dec.readRaw(bytes);
}

test "ParameterList round trip" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var builder = Builder.init(std.testing.allocator, &buf, .little);
    try builder.addProtocolVersion(2, 5);
    try builder.addVendorId(.{ 0x5a, 0x5a });
    try builder.addString(PID_TOPIC_NAME, "ddsz/topic");
    try builder.addU32(PID_PARTICIPANT_BUILTIN_ENDPOINTS, 0x3f);
    try builder.addDuration(PID_PARTICIPANT_LEASE_DURATION, types.Duration.fromMillis(10000));
    try builder.addLocator(PID_METATRAFFIC_UNICAST_LOCATOR, types.Locator.udpV4(.{ 127, 0, 0, 1 }, 7410));
    try builder.addSentinel();

    var it = Iterator{ .data = buf.items, .endian = .little };
    var count: usize = 0;
    while (try it.next()) |param| {
        count += 1;
        switch (param.id) {
            PID_PROTOCOL_VERSION => try std.testing.expectEqualSlices(u8, &.{ 2, 5, 0, 0 }, param.value),
            PID_VENDOR_ID => try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0, 0 }, param.value),
            PID_TOPIC_NAME => try std.testing.expectEqualStrings("ddsz/topic", try readString(param.value, .little)),
            PID_PARTICIPANT_BUILTIN_ENDPOINTS => try std.testing.expectEqual(@as(u32, 0x3f), try readU32(param.value, .little)),
            PID_PARTICIPANT_LEASE_DURATION => {
                const d = try readDuration(param.value, .little);
                try std.testing.expectEqual(@as(i32, 10), d.seconds);
            },
            PID_METATRAFFIC_UNICAST_LOCATOR => {
                const loc = try readLocator(param.value, .little);
                try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &loc.ip4().?);
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 6), count);
    try std.testing.expectEqual(buf.items.len, try findEnd(buf.items, .little));
}

test "ParameterList big endian" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var builder = Builder.init(std.testing.allocator, &buf, .big);
    try builder.addU32(PID_OWNERSHIP_STRENGTH, 7);
    try builder.addSentinel();

    var it = Iterator{ .data = buf.items, .endian = .big };
    const param = (try it.next()).?;
    try std.testing.expectEqual(PID_OWNERSHIP_STRENGTH, param.id);
    try std.testing.expectEqual(@as(u32, 7), try readU32(param.value, .big));
    try std.testing.expect((try it.next()) == null);
}

test "ParameterList rejects truncated input" {
    var it = Iterator{ .data = &.{ 0x15, 0x00, 0x08, 0x00, 1, 2 }, .endian = .little };
    try std.testing.expectError(error.EndOfBuffer, it.next());
}
