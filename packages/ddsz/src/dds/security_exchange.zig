//! DDS Security participant generic message and key-material codec.
//!
//! DDS-Security authentication and cryptographic key exchange run over the
//! builtin ParticipantStatelessMessage endpoint. Its payload is an RTPS
//! serialization of `nn_participant_generic_message`:
//!
//!     message_identity          (GUID + sequence number)
//!     related_message_identity  (GUID + sequence number)
//!     destination_participant_guid
//!     destination_endpoint_guid
//!     source_endpoint_guid
//!     message_class_id          (string)
//!     message_data              (sequence<DataHolder>)
//!       DataHolder: class_id, sequence<Property>, sequence<BinaryProperty>
//!       Property:   name, value (strings)
//!       BinaryProperty: name, value (octet sequence)
//!
//! CycloneDDS serializes this structure with its generic plist serializer in
//! native byte order, with CDR alignment relative to the start of the buffer
//! and no encapsulation header. This module matches that encoding byte for
//! byte; the oracle tests carry a vector produced by the installed CycloneDDS
//! `nn_participant_generic_message_serialize`.
//!
//! The key-exchange token body (`KeyMaterial_AES_GCM_GMAC`, carried as a
//! binary property named "key_material") is also encoded here, matching
//! `DDS_Security_Serialize_KeyMaterial_AES_GCM_GMAC`.

const std = @import("std");

pub const Error = error{
    Truncated,
    InvalidString,
    InvalidSequenceLength,
    PayloadTooLarge,
};

/// DDS-Security message class identifiers (`ddsi_security_msg.h`).
pub const auth_message_class_id = "dds.sec.auth";
pub const auth_request_message_class_id = "dds.sec.auth_request";

/// Authentication token class identifiers (DDS-Security 1.1 §9.5.2.2.2).
pub const auth_token_class_id = "DDS:Auth:PKI-DH:1.0";
pub const auth_request_token_class_id = "DDS:Auth:PKI-DH:1.0+AuthReq";
pub const handshake_request_token_class_id = "DDS:Auth:PKI-DH:1.0+Req";
pub const handshake_reply_token_class_id = "DDS:Auth:PKI-DH:1.0+Reply";
pub const handshake_final_token_class_id = "DDS:Auth:PKI-DH:1.0+Final";

/// Cryptographic token class identifier used for key exchange.
pub const crypto_token_class_id = "DDS:Crypto:AES_GCM_GMAC";

/// Binary property name that carries a serialized `KeyMaterial_AES_GCM_GMAC`.
pub const key_material_property = "key_material";

/// RTPS GUID in wire order: 12-byte prefix followed by a big-endian entity id.
pub const Guid = struct {
    prefix: [12]u8 = [_]u8{0} ** 12,
    entity_id: u32 = 0,

    pub fn eql(a: Guid, b: Guid) bool {
        return std.mem.eql(u8, &a.prefix, &b.prefix) and a.entity_id == b.entity_id;
    }

    pub fn wireBytes(self: Guid) [16]u8 {
        var out: [16]u8 = undefined;
        @memcpy(out[0..12], &self.prefix);
        std.mem.writeInt(u32, out[12..16], self.entity_id, .big);
        return out;
    }

    pub fn fromWireBytes(bytes: *const [16]u8) Guid {
        var guid: Guid = undefined;
        @memcpy(&guid.prefix, bytes[0..12]);
        guid.entity_id = std.mem.readInt(u32, bytes[12..16], .big);
        return guid;
    }
};

pub const MessageIdentity = struct {
    source_guid: Guid = .{},
    sequence_number: i64 = 0,
};

pub const Property = struct {
    name: []const u8,
    value: []const u8,
};

pub const BinaryProperty = struct {
    name: []const u8,
    value: []const u8,
};

pub const DataHolder = struct {
    class_id: []const u8,
    properties: []const Property = &.{},
    binary_properties: []const BinaryProperty = &.{},
};

pub const GenericMessage = struct {
    message_identity: MessageIdentity = .{},
    related_message_identity: MessageIdentity = .{},
    destination_participant_guid: Guid = .{},
    destination_endpoint_guid: Guid = .{},
    source_endpoint_guid: Guid = .{},
    message_class_id: []const u8,
    message_data: []const DataHolder = &.{},
};

/// Participant security attributes advertised in SPDP (PID 0x1005).
pub const ParticipantSecurityInfo = struct {
    participant_security_attributes: u32 = 0,
    plugin_participant_security_attributes: u32 = 0,
};

/// SPDP ParticipantBuiltinTopicData parameter list carrying the identity and
/// permissions tokens (DDS-Security 1.1 §9.5.2.2.1).
pub const ParticipantBuiltinTopicData = struct {
    key: [3]u32 = .{ 0, 0, 0 },
    user_data: []const u8 = &.{},
    identity_token: DataHolder = .{ .class_id = "" },
    permissions_token: DataHolder = .{ .class_id = "" },
    properties: []const Property = &.{},
    binary_properties: []const BinaryProperty = &.{},
    security_info: ParticipantSecurityInfo = .{},
};

/// Parameter ids used by the ParticipantBuiltinTopicData parameter list.
pub const pid_sentinel: u16 = 0x0001;
pub const pid_user_data: u16 = 0x002c;
pub const pid_participant_guid: u16 = 0x0050;
pub const pid_property_list: u16 = 0x0059;
pub const pid_identity_token: u16 = 0x1001;
pub const pid_permissions_token: u16 = 0x1002;
pub const pid_participant_security_info: u16 = 0x1005;

/// Find a property value by name in a DataHolder.
pub fn findProperty(holder: DataHolder, name: []const u8) ?[]const u8 {
    for (holder.properties) |property| {
        if (std.mem.eql(u8, property.name, name)) return property.value;
    }
    return null;
}

/// Find a binary property value by name in a DataHolder.
pub fn findBinaryProperty(holder: DataHolder, name: []const u8) ?[]const u8 {
    for (holder.binary_properties) |property| {
        if (std.mem.eql(u8, property.name, name)) return property.value;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Encoder
// ---------------------------------------------------------------------------

const Encoder = struct {
    gpa: std.mem.Allocator,
    endian: std.builtin.Endian,
    buf: std.ArrayListUnmanaged(u8) = .empty,

    fn init(gpa: std.mem.Allocator, endian: std.builtin.Endian) Encoder {
        return .{ .gpa = gpa, .endian = endian };
    }

    fn deinit(self: *Encoder) void {
        self.buf.deinit(self.gpa);
    }

    fn finish(self: *Encoder) ![]u8 {
        return self.buf.toOwnedSlice(self.gpa);
    }

    fn alignTo(self: *Encoder, alignment: usize) !void {
        const pad = (alignment - (self.buf.items.len % alignment)) % alignment;
        if (pad != 0) @memset(try self.buf.addManyAsSlice(self.gpa, pad), 0);
    }

    fn bytes(self: *Encoder, data: []const u8) !void {
        if (data.len != 0) @memcpy(try self.buf.addManyAsSlice(self.gpa, data.len), data);
    }

    fn writeU32(self: *Encoder, value: u32) !void {
        try self.alignTo(4);
        const dst = try self.buf.addManyAsSlice(self.gpa, 4);
        std.mem.writeInt(u32, dst[0..4], value, self.endian);
    }

    fn writeI64(self: *Encoder, value: i64) !void {
        try self.alignTo(8);
        const dst = try self.buf.addManyAsSlice(self.gpa, 8);
        std.mem.writeInt(i64, dst[0..8], value, self.endian);
    }

    fn string(self: *Encoder, value: []const u8) !void {
        try self.writeU32(@intCast(value.len + 1));
        try self.bytes(value);
        try self.bytes(&[_]u8{0});
    }

    fn octetSeq(self: *Encoder, value: []const u8) !void {
        try self.writeU32(@intCast(value.len));
        try self.bytes(value);
    }

    fn guid(self: *Encoder, value: Guid) !void {
        // XG is copied raw; the entity id is always big-endian on the wire.
        try self.bytes(&value.prefix);
        var entity: [4]u8 = undefined;
        std.mem.writeInt(u32, &entity, value.entity_id, .big);
        try self.bytes(&entity);
    }

    fn identity(self: *Encoder, value: MessageIdentity) !void {
        try self.guid(value.source_guid);
        try self.writeI64(value.sequence_number);
    }

    fn genericMessage(self: *Encoder, msg: GenericMessage) !void {
        try self.identity(msg.message_identity);
        try self.identity(msg.related_message_identity);
        try self.guid(msg.destination_participant_guid);
        try self.guid(msg.destination_endpoint_guid);
        try self.guid(msg.source_endpoint_guid);
        try self.string(msg.message_class_id);

        try self.writeU32(@intCast(msg.message_data.len));
        for (msg.message_data) |holder| try self.dataHolder(holder);
    }

    fn dataHolder(self: *Encoder, holder: DataHolder) !void {
        try self.string(holder.class_id);
        try self.propertySeq(holder.properties);
        try self.binaryPropertySeq(holder.binary_properties);
    }

    fn propertySeq(self: *Encoder, properties: []const Property) !void {
        try self.writeU32(@intCast(properties.len));
        for (properties) |property| {
            try self.string(property.name);
            try self.string(property.value);
        }
    }

    fn binaryPropertySeq(self: *Encoder, properties: []const BinaryProperty) !void {
        try self.writeU32(@intCast(properties.len));
        for (properties) |property| {
            try self.string(property.name);
            try self.octetSeq(property.value);
        }
    }

    fn writeU16Be(self: *Encoder, value: u16) !void {
        try self.alignTo(2);
        const dst = try self.buf.addManyAsSlice(self.gpa, 2);
        std.mem.writeInt(u16, dst[0..2], value, .big);
    }

    fn parameterHeader(self: *Encoder, pid: u16, len: u16) !void {
        try self.alignTo(4);
        const dst = try self.buf.addManyAsSlice(self.gpa, 4);
        std.mem.writeInt(u16, dst[0..2], pid, .big);
        std.mem.writeInt(u16, dst[2..4], len, .big);
    }

    fn beginLengthParameter(self: *Encoder, pid: u16) !usize {
        try self.parameterHeader(pid, 0);
        return self.buf.items.len - 4;
    }

    fn endLengthParameter(self: *Encoder, marker: usize) !void {
        const payload_len = self.buf.items.len - marker - 4;
        if (payload_len > 0xffff) return error.PayloadTooLarge;
        std.mem.writeInt(u16, self.buf.items[marker + 2 ..][0..2], @intCast(payload_len), .big);
    }

    fn participantBuiltinTopicData(self: *Encoder, data: ParticipantBuiltinTopicData) !void {
        try self.parameterHeader(pid_participant_guid, 16);
        for (data.key) |word| try self.writeU32(word);
        try self.writeU32(0);

        if (data.user_data.len != 0) {
            // CycloneDDS writes the octet-sequence length as the parameter
            // length even though the payload also carries a CDR length
            // prefix; replicate it for byte compatibility.
            try self.parameterHeader(pid_user_data, @intCast(data.user_data.len));
            try self.writeU32(@intCast(data.user_data.len));
            try self.bytes(data.user_data);
        }

        var marker = try self.beginLengthParameter(pid_identity_token);
        try self.dataHolder(data.identity_token);
        try self.endLengthParameter(marker);

        marker = try self.beginLengthParameter(pid_permissions_token);
        try self.dataHolder(data.permissions_token);
        try self.endLengthParameter(marker);

        marker = try self.beginLengthParameter(pid_property_list);
        try self.propertySeq(data.properties);
        if (data.binary_properties.len != 0) try self.binaryPropertySeq(data.binary_properties);
        try self.endLengthParameter(marker);

        try self.parameterHeader(pid_participant_security_info, 8);
        try self.writeU32(data.security_info.participant_security_attributes);
        try self.writeU32(data.security_info.plugin_participant_security_attributes);

        try self.parameterHeader(pid_sentinel, 0);
    }

    fn keyMaterial(self: *Encoder, km: KeyMaterialAesGcmGmac) !void {
        try self.bytes(&km.transformation_kind);
        try self.octetSeq(km.master_salt);
        try self.bytes(&km.sender_key_id);
        try self.octetSeq(km.master_sender_key);
        try self.bytes(&km.receiver_specific_key_id);
        try self.octetSeq(km.master_receiver_specific_key);
    }
};

/// Encode a participant generic message in little-endian CDR, the form used
/// by CycloneDDS on little-endian hosts.
pub fn encodeGenericMessage(gpa: std.mem.Allocator, msg: GenericMessage) ![]u8 {
    return encodeGenericMessageEndian(gpa, msg, .little);
}

pub fn encodeGenericMessageEndian(
    gpa: std.mem.Allocator,
    msg: GenericMessage,
    endian: std.builtin.Endian,
) ![]u8 {
    var enc = Encoder.init(gpa, endian);
    errdefer enc.deinit();
    try enc.genericMessage(msg);
    return enc.finish();
}

// ---------------------------------------------------------------------------
// Decoder
// ---------------------------------------------------------------------------

const Decoder = struct {
    bytes: []const u8,
    arena: std.mem.Allocator,
    endian: std.builtin.Endian,
    pos: usize = 0,

    fn alignTo(self: *Decoder, alignment: usize) Error!void {
        const aligned = std.mem.alignForward(usize, self.pos, alignment);
        if (aligned > self.bytes.len) return error.Truncated;
        self.pos = aligned;
    }

    fn take(self: *Decoder, n: usize) Error![]const u8 {
        if (n > self.bytes.len - self.pos) return error.Truncated;
        const out = self.bytes[self.pos..][0..n];
        self.pos += n;
        return out;
    }

    fn readU32(self: *Decoder) Error!u32 {
        try self.alignTo(4);
        const raw = try self.take(4);
        return std.mem.readInt(u32, raw[0..4], self.endian);
    }

    fn readI64(self: *Decoder) Error!i64 {
        try self.alignTo(8);
        const raw = try self.take(8);
        return std.mem.readInt(i64, raw[0..8], self.endian);
    }

    fn string(self: *Decoder) ![]const u8 {
        const len = try self.readU32();
        if (len == 0) return error.InvalidString;
        const raw = try self.take(len);
        if (raw[len - 1] != 0) return error.InvalidString;
        return self.arena.dupe(u8, raw[0 .. len - 1]);
    }

    fn octetSeq(self: *Decoder) Error![]const u8 {
        const len = try self.readU32();
        return self.take(len);
    }

    fn guid(self: *Decoder) Error!Guid {
        const raw = try self.take(16);
        var result: Guid = undefined;
        @memcpy(&result.prefix, raw[0..12]);
        result.entity_id = std.mem.readInt(u32, raw[12..16], .big);
        return result;
    }

    fn identity(self: *Decoder) Error!MessageIdentity {
        return .{
            .source_guid = try self.guid(),
            .sequence_number = try self.readI64(),
        };
    }

    fn checkCount(self: *Decoder, count: u32, min_element_size: usize) Error!void {
        const remaining = self.bytes.len - self.pos;
        if (count > remaining / min_element_size) return error.InvalidSequenceLength;
    }

    fn genericMessage(self: *Decoder) !GenericMessage {
        var msg = GenericMessage{
            .message_identity = try self.identity(),
            .related_message_identity = try self.identity(),
            .destination_participant_guid = try self.guid(),
            .destination_endpoint_guid = try self.guid(),
            .source_endpoint_guid = try self.guid(),
            .message_class_id = try self.string(),
            .message_data = &.{},
        };

        const holder_count = try self.readU32();
        try self.checkCount(holder_count, 8);
        if (holder_count != 0) {
            const holders = try self.arena.alloc(DataHolder, holder_count);
            for (holders) |*holder| holder.* = try self.dataHolder();
            msg.message_data = holders;
        }
        return msg;
    }

    fn dataHolder(self: *Decoder) !DataHolder {
        var holder = DataHolder{
            .class_id = try self.string(),
            .properties = &.{},
            .binary_properties = &.{},
        };
        holder.properties = try self.propertySeq();
        holder.binary_properties = try self.binaryPropertySeq();
        return holder;
    }

    fn propertySeq(self: *Decoder) ![]Property {
        const count = try self.readU32();
        try self.checkCount(count, 8);
        if (count == 0) return &.{};
        const properties = try self.arena.alloc(Property, count);
        for (properties) |*property| {
            property.* = .{
                .name = try self.string(),
                .value = try self.string(),
            };
        }
        return properties;
    }

    fn binaryPropertySeq(self: *Decoder) ![]BinaryProperty {
        const count = try self.readU32();
        try self.checkCount(count, 8);
        if (count == 0) return &.{};
        const properties = try self.arena.alloc(BinaryProperty, count);
        for (properties) |*property| {
            property.* = .{
                .name = try self.string(),
                .value = try self.octetSeq(),
            };
        }
        return properties;
    }

    fn readU16Be(self: *Decoder) Error!u16 {
        try self.alignTo(2);
        const raw = try self.take(2);
        return std.mem.readInt(u16, raw[0..2], .big);
    }

    fn participantBuiltinTopicData(self: *Decoder) !ParticipantBuiltinTopicData {
        var data: ParticipantBuiltinTopicData = .{};
        while (true) {
            try self.alignTo(4);
            if (self.pos == self.bytes.len) return error.Truncated;
            const pid = try self.readU16Be();
            const len = try self.readU16Be();
            if (len > self.bytes.len - self.pos) return error.Truncated;
            switch (pid) {
                pid_participant_guid => {
                    data.key = .{ try self.readU32(), try self.readU32(), try self.readU32() };
                    _ = try self.readU32();
                },
                pid_user_data => data.user_data = try self.octetSeq(),
                pid_identity_token => data.identity_token = try self.dataHolder(),
                pid_permissions_token => data.permissions_token = try self.dataHolder(),
                pid_property_list => {
                    const before = self.pos;
                    data.properties = try self.propertySeq();
                    try self.alignTo(4);
                    const consumed = self.pos - before;
                    // CycloneDDS does not pad the property-list payload when
                    // the binary sequence is absent, so alignment may move
                    // past the declared length. Treat that as "no binary
                    // properties"; the next parameter starts at the aligned
                    // position either way.
                    if (consumed <= len and len - consumed >= 4)
                        data.binary_properties = try self.binaryPropertySeq();
                },
                pid_participant_security_info => {
                    data.security_info = .{
                        .participant_security_attributes = try self.readU32(),
                        .plugin_participant_security_attributes = try self.readU32(),
                    };
                },
                pid_sentinel => break,
                else => _ = try self.take(len),
            }
        }
        return data;
    }

    fn keyMaterial(self: *Decoder) Error!KeyMaterialAesGcmGmac {
        var km: KeyMaterialAesGcmGmac = undefined;
        @memcpy(&km.transformation_kind, try self.take(4));
        km.master_salt = try self.octetSeq();
        @memcpy(&km.sender_key_id, try self.take(4));
        km.master_sender_key = try self.octetSeq();
        @memcpy(&km.receiver_specific_key_id, try self.take(4));
        km.master_receiver_specific_key = try self.octetSeq();
        return km;
    }
};

/// Decode a participant generic message. All returned slices are allocated
/// from `arena`; the input buffer is only borrowed during the call.
pub fn decodeGenericMessage(
    arena: std.mem.Allocator,
    bytes: []const u8,
    endian: std.builtin.Endian,
) !GenericMessage {
    var dec = Decoder{ .bytes = bytes, .arena = arena, .endian = endian };
    return dec.genericMessage();
}

/// Decode a little-endian participant generic message.
pub fn decodeGenericMessageLe(arena: std.mem.Allocator, bytes: []const u8) !GenericMessage {
    return decodeGenericMessage(arena, bytes, .little);
}

// ---------------------------------------------------------------------------
// KeyMaterial_AES_GCM_GMAC
// ---------------------------------------------------------------------------

pub const KeyMaterialAesGcmGmac = struct {
    /// Wire octets of the CryptoTransformKind, e.g. { 0, 0, 0, 2 }.
    transformation_kind: [4]u8 = .{ 0, 0, 0, 0 },
    master_salt: []const u8 = &.{},
    sender_key_id: [4]u8 = .{ 0, 0, 0, 0 },
    master_sender_key: []const u8 = &.{},
    receiver_specific_key_id: [4]u8 = .{ 0, 0, 0, 0 },
    master_receiver_specific_key: []const u8 = &.{},

    pub fn transformKind(self: KeyMaterialAesGcmGmac) ?u32 {
        const kind = std.mem.readInt(u32, &self.transformation_kind, .big);
        return kind;
    }
};

pub fn encodeKeyMaterial(
    gpa: std.mem.Allocator,
    km: KeyMaterialAesGcmGmac,
    endian: std.builtin.Endian,
) ![]u8 {
    var enc = Encoder.init(gpa, endian);
    errdefer enc.deinit();
    try enc.keyMaterial(km);
    return enc.finish();
}

/// Decode a KeyMaterial_AES_GCM_GMAC token. Returned slices point into
/// `bytes`; the caller must keep the buffer alive.
pub fn decodeKeyMaterial(bytes: []const u8, endian: std.builtin.Endian) Error!KeyMaterialAesGcmGmac {
    var dec = Decoder{ .bytes = bytes, .arena = undefined, .endian = endian };
    return dec.keyMaterial();
}

/// Encode a single DataHolder (identity/permissions/crypto token body).
pub fn encodeDataHolder(
    gpa: std.mem.Allocator,
    holder: DataHolder,
    endian: std.builtin.Endian,
) ![]u8 {
    var enc = Encoder.init(gpa, endian);
    errdefer enc.deinit();
    try enc.dataHolder(holder);
    return enc.finish();
}

/// Decode a single DataHolder. Returned slices are allocated from `arena`.
pub fn decodeDataHolder(
    arena: std.mem.Allocator,
    bytes: []const u8,
    endian: std.builtin.Endian,
) !DataHolder {
    var dec = Decoder{ .bytes = bytes, .arena = arena, .endian = endian };
    return dec.dataHolder();
}

/// Encode a BinaryProperty sequence (also the `BinaryPropertyArray` form used
/// as the input of DDS-Security handshake hashes and signatures).
pub fn encodeBinaryPropertyArray(
    gpa: std.mem.Allocator,
    properties: []const BinaryProperty,
    endian: std.builtin.Endian,
) ![]u8 {
    var enc = Encoder.init(gpa, endian);
    errdefer enc.deinit();
    try enc.binaryPropertySeq(properties);
    return enc.finish();
}

/// Encode the SPDP ParticipantBuiltinTopicData parameter list carrying the
/// identity/permissions tokens. The security serializer is always
/// big-endian, unlike the generic participant message.
pub fn encodeParticipantBuiltinTopicData(
    gpa: std.mem.Allocator,
    data: ParticipantBuiltinTopicData,
) ![]u8 {
    var enc = Encoder.init(gpa, .big);
    errdefer enc.deinit();
    try enc.participantBuiltinTopicData(data);
    return enc.finish();
}

/// Decode a ParticipantBuiltinTopicData parameter list. All returned slices
/// are allocated from `arena`; the input buffer is only borrowed.
pub fn decodeParticipantBuiltinTopicData(
    arena: std.mem.Allocator,
    bytes: []const u8,
) !ParticipantBuiltinTopicData {
    var dec = Decoder{ .bytes = bytes, .arena = arena, .endian = .big };
    return dec.participantBuiltinTopicData();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Parse "aa bb cc" hex into a fixed array at comptime.
fn hexBytes(comptime hex: []const u8) [(hex.len + 1) / 3]u8 {
    var out: [(hex.len + 1) / 3]u8 = undefined;
    for (&out, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, hex[i * 3 .. i * 3 + 2], 16) catch unreachable;
    }
    return out;
}

// Produced by the installed CycloneDDS 0.10.5
// `nn_participant_generic_message_serialize` for the message built below.
const oracle_generic_hex =
    "13 12 11 10 17 16 15 14 1b 1a 19 18 00 00 01 02 2a 00 00 00 00 00 00 00 " ++
    "33 32 31 30 37 36 35 34 3b 3a 39 38 00 00 01 02 07 00 00 00 00 00 00 00 " ++
    "23 22 21 20 27 26 25 24 2b 2a 29 28 00 00 00 03 " ++
    "00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 " ++
    "00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 " ++
    "0d 00 00 00 64 64 73 2e 73 65 63 2e 61 75 74 68 00 00 00 00 02 00 00 00 " ++
    "18 00 00 00 44 44 53 3a 41 75 74 68 3a 50 4b 49 2d 44 48 3a 31 2e 30 2b 52 65 71 00 " ++
    "02 00 00 00 16 00 00 00 64 64 73 2e 73 65 63 2e 61 75 74 68 2e 69 64 65 6e 74 69 74 79 00 00 00 " ++
    "0c 00 00 00 63 65 72 74 69 66 69 63 61 74 65 00 " ++
    "20 00 00 00 64 64 73 2e 73 65 63 2e 61 75 74 68 2e 69 64 65 6e 74 69 74 79 5f 61 6c 67 6f 72 69 74 68 6d 00 " ++
    "12 00 00 00 52 53 41 53 53 41 2d 50 53 53 2d 53 48 41 32 35 36 00 00 00 " ++
    "01 00 00 00 0a 00 00 00 63 68 61 6c 6c 65 6e 67 65 00 00 00 03 00 00 00 de ad be 00 " ++
    "18 00 00 00 44 44 53 3a 41 75 74 68 3a 50 4b 49 2d 44 48 3a 31 2e 30 2b 52 65 71 00 " ++
    "00 00 00 00 00 00 00 00";

fn oracleGuid(comptime prefix: [12]u8, entity: u32) Guid {
    return .{ .prefix = prefix, .entity_id = entity };
}

fn oracleMessage() GenericMessage {
    const properties = [_]Property{
        .{ .name = "dds.sec.auth.identity", .value = "certificate" },
        .{ .name = "dds.sec.auth.identity_algorithm", .value = "RSASSA-PSS-SHA256" },
    };
    const binary_properties = [_]BinaryProperty{
        .{ .name = "challenge", .value = &[_]u8{ 0xde, 0xad, 0xbe } },
    };
    const holders = [_]DataHolder{
        .{
            .class_id = handshake_request_token_class_id,
            .properties = &properties,
            .binary_properties = &binary_properties,
        },
        .{ .class_id = handshake_request_token_class_id },
    };
    return .{
        .message_identity = .{
            .source_guid = oracleGuid(.{ 0x13, 0x12, 0x11, 0x10, 0x17, 0x16, 0x15, 0x14, 0x1b, 0x1a, 0x19, 0x18 }, 0x00000102),
            .sequence_number = 42,
        },
        .related_message_identity = .{
            .source_guid = oracleGuid(.{ 0x33, 0x32, 0x31, 0x30, 0x37, 0x36, 0x35, 0x34, 0x3b, 0x3a, 0x39, 0x38 }, 0x00000102),
            .sequence_number = 7,
        },
        .destination_participant_guid = oracleGuid(.{ 0x23, 0x22, 0x21, 0x20, 0x27, 0x26, 0x25, 0x24, 0x2b, 0x2a, 0x29, 0x28 }, 3),
        .message_class_id = auth_message_class_id,
        .message_data = &holders,
    };
}

test "security exchange: generic message encoding matches CycloneDDS" {
    const expected = hexBytes(oracle_generic_hex);
    const encoded = try encodeGenericMessage(testing.allocator, oracleMessage());
    defer testing.allocator.free(encoded);
    try testing.expectEqualSlices(u8, &expected, encoded);
}

test "security exchange: generic message decodes CycloneDDS bytes" {
    const bytes = hexBytes(oracle_generic_hex);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const msg = try decodeGenericMessageLe(arena.allocator(), &bytes);
    try testing.expectEqual(@as(i64, 42), msg.message_identity.sequence_number);
    try testing.expectEqual(@as(i64, 7), msg.related_message_identity.sequence_number);
    try testing.expectEqual(@as(u32, 0x00000102), msg.message_identity.source_guid.entity_id);
    try testing.expectEqual(@as(u32, 3), msg.destination_participant_guid.entity_id);
    try testing.expectEqualSlices(u8, auth_message_class_id, msg.message_class_id);
    try testing.expectEqual(@as(usize, 2), msg.message_data.len);

    const holder = msg.message_data[0];
    try testing.expectEqualSlices(u8, handshake_request_token_class_id, holder.class_id);
    try testing.expectEqual(@as(usize, 2), holder.properties.len);
    try testing.expectEqualStrings("certificate", findProperty(holder, "dds.sec.auth.identity").?);
    try testing.expectEqualStrings("RSASSA-PSS-SHA256", findProperty(holder, "dds.sec.auth.identity_algorithm").?);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xde, 0xad, 0xbe }, findBinaryProperty(holder, "challenge").?);
    try testing.expectEqual(@as(usize, 0), msg.message_data[1].properties.len);
    try testing.expectEqual(@as(usize, 0), msg.message_data[1].binary_properties.len);

    // Re-encoding the decoded message reproduces the oracle bytes exactly.
    const encoded = try encodeGenericMessage(testing.allocator, msg);
    defer testing.allocator.free(encoded);
    try testing.expectEqualSlices(u8, &bytes, encoded);
}

test "security exchange: generic message big-endian round trip" {
    const msg = oracleMessage();
    const encoded = try encodeGenericMessageEndian(testing.allocator, msg, .big);
    defer testing.allocator.free(encoded);
    try testing.expect(!std.mem.eql(u8, encoded[0..16], &[_]u8{0} ** 16));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const decoded = try decodeGenericMessage(arena.allocator(), encoded, .big);
    try testing.expectEqual(@as(i64, 42), decoded.message_identity.sequence_number);
    try testing.expectEqualStrings("certificate", findProperty(decoded.message_data[0], "dds.sec.auth.identity").?);

    // The same bytes must not decode as little-endian.
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    try testing.expectError(error.Truncated, decodeGenericMessage(arena2.allocator(), encoded, .little));
}

test "security exchange: truncated generic messages are rejected" {
    const bytes = hexBytes(oracle_generic_hex);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        if (decodeGenericMessage(arena.allocator(), bytes[0..i], .little)) |_| {
            return error.TestExpectedError;
        } else |_| {}
    }
}

test "security exchange: malformed generic messages are rejected" {
    const bytes = hexBytes(oracle_generic_hex);

    // String without a terminating NUL.
    var bad_string = bytes;
    const cert = std.mem.indexOf(u8, &bad_string, "certificate\x00").?;
    bad_string[cert + "certificate".len] = 'x';
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidString, decodeGenericMessage(arena.allocator(), &bad_string, .little));

    // Zero string length is not a valid CDR string.
    var zero_len = bytes;
    const auth = std.mem.indexOf(u8, &zero_len, "dds.sec.auth\x00").?;
    std.mem.writeInt(u32, zero_len[auth - 4 ..][0..4], 0, .little);
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    try testing.expectError(error.InvalidString, decodeGenericMessage(arena2.allocator(), &zero_len, .little));

    // Absurd sequence count is rejected before allocating.
    var huge_count = bytes;
    const holders_off = std.mem.alignForward(usize, auth + "dds.sec.auth\x00".len, 4);
    std.mem.writeInt(u32, huge_count[holders_off..][0..4], 0xffffffff, .little);
    var arena3 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena3.deinit();
    try testing.expectError(error.InvalidSequenceLength, decodeGenericMessage(arena3.allocator(), &huge_count, .little));
}

// Produced by the installed CycloneDDS 0.10.5
// `DDS_Security_Serialize_KeyMaterial_AES_GCM_GMAC`.
const oracle_key_material_hex =
    "00 00 00 02 " ++
    "10 00 00 00 40 41 42 43 44 45 46 47 48 49 4a 4b 4c 4d 4e 4f " ++
    "11 22 33 44 " ++
    "10 00 00 00 50 51 52 53 54 55 56 57 58 59 5a 5b 5c 5d 5e 5f " ++
    "00 00 00 00 " ++
    "10 00 00 00 60 61 62 63 64 65 66 67 68 69 6a 6b 6c 6d 6e 6f";

test "security exchange: key material matches CycloneDDS" {
    const expected = hexBytes(oracle_key_material_hex);
    var salt: [16]u8 = undefined;
    var sender: [16]u8 = undefined;
    var receiver: [16]u8 = undefined;
    for (&salt, 0..) |*b, i| b.* = @intCast(0x40 + i);
    for (&sender, 0..) |*b, i| b.* = @intCast(0x50 + i);
    for (&receiver, 0..) |*b, i| b.* = @intCast(0x60 + i);

    const km = KeyMaterialAesGcmGmac{
        .transformation_kind = .{ 0, 0, 0, 2 },
        .master_salt = &salt,
        .sender_key_id = .{ 0x11, 0x22, 0x33, 0x44 },
        .master_sender_key = &sender,
        .receiver_specific_key_id = .{ 0, 0, 0, 0 },
        .master_receiver_specific_key = &receiver,
    };
    const encoded = try encodeKeyMaterial(testing.allocator, km, .little);
    defer testing.allocator.free(encoded);
    try testing.expectEqualSlices(u8, &expected, encoded);

    const decoded = try decodeKeyMaterial(&expected, .little);
    try testing.expectEqual(@as(u32, 2), decoded.transformKind().?);
    try testing.expectEqualSlices(u8, &salt, decoded.master_salt);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x11, 0x22, 0x33, 0x44 }, &decoded.sender_key_id);
    try testing.expectEqualSlices(u8, &sender, decoded.master_sender_key);
    try testing.expectEqualSlices(u8, &receiver, decoded.master_receiver_specific_key);

    const big = try encodeKeyMaterial(testing.allocator, km, .big);
    defer testing.allocator.free(big);
    const decoded_big = try decodeKeyMaterial(big, .big);
    try testing.expectEqualSlices(u8, &salt, decoded_big.master_salt);
    try testing.expectEqual(@as(u32, 2), decoded_big.transformKind().?);

    try testing.expectError(error.Truncated, decodeKeyMaterial(expected[0 .. expected.len - 1], .little));
}

test "security exchange: GUID wire bytes round trip" {
    const guid = oracleGuid(.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 }, 0x000001c1);
    const wire = guid.wireBytes();
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 0x00, 0x00, 0x01, 0xc1 }, &wire);
    const back = Guid.fromWireBytes(&wire);
    try testing.expect(guid.eql(back));
}

// Produced by the installed CycloneDDS 0.10.5
// `DDS_Security_Serialize_ParticipantBuiltinTopicData`.
const oracle_participant_data_hex =
    "00 50 00 10 11 22 33 44 55 66 77 88 99 aa bb cc " ++
    "00 00 00 00 00 2c 00 03 00 00 00 03 01 02 03 00 " ++
    "10 01 00 c4 00 00 00 1c 44 44 53 3a 41 75 74 68 " ++
    "3a 50 4b 49 2d 44 48 3a 31 2e 30 2b 41 75 74 68 " ++
    "52 65 71 00 00 00 00 02 00 00 00 16 64 64 73 2e " ++
    "73 65 63 2e 61 75 74 68 2e 69 64 65 6e 74 69 74 " ++
    "79 00 00 00 00 00 00 15 69 64 65 6e 74 69 74 79 " ++
    "2d 63 65 72 74 69 66 69 63 61 74 65 00 00 00 00 " ++
    "00 00 00 20 64 64 73 2e 73 65 63 2e 61 75 74 68 " ++
    "2e 69 64 65 6e 74 69 74 79 5f 61 6c 67 6f 72 69 " ++
    "74 68 6d 00 00 00 00 12 52 53 41 53 53 41 2d 50 " ++
    "53 53 2d 53 48 41 32 35 36 00 00 00 00 00 00 01 " ++
    "00 00 00 19 64 64 73 2e 73 65 63 2e 61 75 74 68 " ++
    "2e 69 64 65 6e 74 69 74 79 5f 63 61 00 00 00 00 " ++
    "00 00 00 04 ca fe ba be 10 02 00 64 00 00 00 19 " ++
    "44 44 53 3a 50 65 72 6d 3a 31 2e 30 2b 50 65 72 " ++
    "6d 69 73 73 69 6f 6e 73 00 00 00 00 00 00 00 01 " ++
    "00 00 00 19 64 64 73 2e 73 65 63 2e 70 65 72 6d " ++
    "2e 70 65 72 6d 69 73 73 69 6f 6e 73 00 00 00 00 " ++
    "00 00 00 15 70 65 72 6d 69 73 73 69 6f 6e 73 2d " ++
    "64 6f 63 75 6d 65 6e 74 00 00 00 00 00 00 00 00 " ++
    "00 59 00 4a 00 00 00 01 00 00 00 12 64 64 73 2e " ++
    "73 65 63 2e 61 74 74 72 2e 74 65 73 74 00 00 00 " ++
    "00 00 00 06 76 61 6c 75 65 00 00 00 00 00 00 01 " ++
    "00 00 00 14 64 64 73 2e 73 65 63 2e 61 74 74 72 " ++
    "2e 62 69 6e 61 72 79 00 00 00 00 02 55 66 00 00 " ++
    "10 05 00 08 00 00 00 0f 00 00 00 03 00 01 00 00 ";

fn oracleParticipantData() ParticipantBuiltinTopicData {
    const identity_properties = [_]Property{
        .{ .name = "dds.sec.auth.identity", .value = "identity-certificate" },
        .{ .name = "dds.sec.auth.identity_algorithm", .value = "RSASSA-PSS-SHA256" },
    };
    const identity_binary = [_]BinaryProperty{
        .{ .name = "dds.sec.auth.identity_ca", .value = &[_]u8{ 0xca, 0xfe, 0xba, 0xbe } },
    };
    const permissions_properties = [_]Property{
        .{ .name = "dds.sec.perm.permissions", .value = "permissions-document" },
    };
    const qos_properties = [_]Property{
        .{ .name = "dds.sec.attr.test", .value = "value" },
    };
    const qos_binary = [_]BinaryProperty{
        .{ .name = "dds.sec.attr.binary", .value = &[_]u8{ 0x55, 0x66 } },
    };
    return .{
        .key = .{ 0x11223344, 0x55667788, 0x99aabbcc },
        .user_data = &[_]u8{ 1, 2, 3 },
        .identity_token = .{
            .class_id = auth_request_token_class_id,
            .properties = &identity_properties,
            .binary_properties = &identity_binary,
        },
        .permissions_token = .{
            .class_id = "DDS:Perm:1.0+Permissions",
            .properties = &permissions_properties,
        },
        .properties = &qos_properties,
        .binary_properties = &qos_binary,
        .security_info = .{
            .participant_security_attributes = 0x0000000f,
            .plugin_participant_security_attributes = 0x00000003,
        },
    };
}

test "security exchange: participant builtin topic data matches CycloneDDS" {
    const expected = hexBytes(oracle_participant_data_hex);
    const encoded = try encodeParticipantBuiltinTopicData(testing.allocator, oracleParticipantData());
    defer testing.allocator.free(encoded);
    try testing.expectEqualSlices(u8, &expected, encoded);
}

test "security exchange: participant builtin topic data decodes CycloneDDS bytes" {
    const bytes = hexBytes(oracle_participant_data_hex);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const data = try decodeParticipantBuiltinTopicData(arena.allocator(), &bytes);

    try testing.expectEqualSlices(u32, &[_]u32{ 0x11223344, 0x55667788, 0x99aabbcc }, &data.key);
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3 }, data.user_data);
    try testing.expectEqualSlices(u8, auth_request_token_class_id, data.identity_token.class_id);
    try testing.expectEqualStrings("identity-certificate", findProperty(data.identity_token, "dds.sec.auth.identity").?);
    try testing.expectEqualStrings("RSASSA-PSS-SHA256", findProperty(data.identity_token, "dds.sec.auth.identity_algorithm").?);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xca, 0xfe, 0xba, 0xbe }, findBinaryProperty(data.identity_token, "dds.sec.auth.identity_ca").?);
    try testing.expectEqualStrings("DDS:Perm:1.0+Permissions", data.permissions_token.class_id);
    try testing.expectEqualStrings("permissions-document", findProperty(data.permissions_token, "dds.sec.perm.permissions").?);
    try testing.expectEqualStrings("value", findProperty(.{ .class_id = "", .properties = data.properties }, "dds.sec.attr.test").?);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x55, 0x66 }, findBinaryProperty(.{ .class_id = "", .binary_properties = data.binary_properties }, "dds.sec.attr.binary").?);
    try testing.expectEqual(@as(u32, 0x0f), data.security_info.participant_security_attributes);
    try testing.expectEqual(@as(u32, 3), data.security_info.plugin_participant_security_attributes);

    const encoded = try encodeParticipantBuiltinTopicData(testing.allocator, data);
    defer testing.allocator.free(encoded);
    try testing.expectEqualSlices(u8, &bytes, encoded);
}

test "security exchange: truncated participant data is rejected" {
    const bytes = hexBytes(oracle_participant_data_hex);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        if (decodeParticipantBuiltinTopicData(arena.allocator(), bytes[0..i])) |_| {
            return error.TestExpectedError;
        } else |_| {}
    }
}

test "security exchange: participant data without user data or binary properties" {
    var data = oracleParticipantData();
    data.user_data = &.{};
    data.binary_properties = &.{};
    const encoded = try encodeParticipantBuiltinTopicData(testing.allocator, data);
    defer testing.allocator.free(encoded);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const decoded = try decodeParticipantBuiltinTopicData(arena.allocator(), encoded);
    try testing.expectEqual(@as(usize, 0), decoded.user_data.len);
    try testing.expectEqual(@as(usize, 0), decoded.binary_properties.len);
    try testing.expectEqualStrings("value", findProperty(.{ .class_id = "", .properties = decoded.properties }, "dds.sec.attr.test").?);
}

test "security exchange: oversized identity token is rejected" {
    const big = try testing.allocator.alloc(u8, 70000);
    defer testing.allocator.free(big);
    @memset(big, 'a');

    var data = oracleParticipantData();
    data.identity_token = .{
        .class_id = auth_request_token_class_id,
        .properties = &.{.{ .name = "big", .value = big }},
    };
    try testing.expectError(error.PayloadTooLarge, encodeParticipantBuiltinTopicData(testing.allocator, data));
}

test "security exchange: unknown participant parameters are skipped" {
    const bytes = hexBytes(oracle_participant_data_hex);
    const sentinel_off = bytes.len - 4;
    const with_unknown = try testing.allocator.alloc(u8, bytes.len + 8);
    defer testing.allocator.free(with_unknown);

    @memcpy(with_unknown[0..sentinel_off], bytes[0..sentinel_off]);
    std.mem.writeInt(u16, with_unknown[sentinel_off..][0..2], 0x00ff, .big);
    std.mem.writeInt(u16, with_unknown[sentinel_off + 2 ..][0..2], 4, .big);
    @memcpy(with_unknown[sentinel_off + 4 ..][0..4], "skip");
    @memcpy(with_unknown[sentinel_off + 8 ..][0..4], bytes[sentinel_off..][0..4]);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const data = try decodeParticipantBuiltinTopicData(arena.allocator(), with_unknown);
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3 }, data.user_data);
    try testing.expectEqualStrings("permissions-document", findProperty(data.permissions_token, "dds.sec.perm.permissions").?);
}

test "fuzz: random security token payloads do not panic" {
    var prng = std.Random.DefaultPrng.init(0x73656374);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var iter: usize = 0;
    while (iter < 2000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        _ = decodeGenericMessage(arena, buf[0..len], .little) catch {};
        _ = decodeGenericMessage(arena, buf[0..len], .big) catch {};
        _ = decodeKeyMaterial(buf[0..len], .little) catch {};
        _ = decodeKeyMaterial(buf[0..len], .big) catch {};
        _ = decodeDataHolder(arena, buf[0..len], .little) catch {};
        _ = decodeDataHolder(arena, buf[0..len], .big) catch {};
        _ = decodeParticipantBuiltinTopicData(arena, buf[0..len]) catch {};
    }
}
