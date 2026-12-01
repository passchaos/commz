//! DDS-Security endpoint cryptography: per-writer key material, crypto
//! tokens, and ParticipantVolatileMessageSecure framing.
//!
//! The authentication handshake yields participant key-exchange material.
//! Each DataWriter then generates its own master salt/sender key (CycloneDDS
//! `register_local_datawriter` + `generate_key`), protects its serialized
//! payloads and submessages with session keys derived from that material, and
//! hands the material to matched remote readers in
//! `DDS:Crypto:AES_GCM_GMAC` tokens carried by the builtin volatile secure
//! endpoint (DDS-Security 1.1 §9.5.3.3, class ids `dds.sec.*_crypto_tokens`).

const std = @import("std");
const exchange = @import("security_exchange.zig");
const security = @import("security.zig");
const keyexchange = @import("security_keyexchange.zig");
const types = @import("../rtps/types.zig");

/// CycloneDDS entity ids for the builtin ParticipantVolatileMessageSecure
/// endpoints (q_rtps.h).
pub const volatile_secure_writer: u32 = 0xff0202c3;
pub const volatile_secure_reader: u32 = 0xff0202c4;

pub const datawriter_tokens_class_id = "dds.sec.datawriter_crypto_tokens";
pub const datareader_tokens_class_id = "dds.sec.datareader_crypto_tokens";
pub const participant_tokens_class_id = "dds.sec.participant_crypto_tokens";

/// Serialized `KeyMaterial_AES_GCM_GMAC` size with AES-256 keys and no
/// receiver-specific key: 6 * u32 + 2 * 32.
pub const key_material_size = 6 * 4 + 2 * 32;

pub const Error = exchange.Error || std.mem.Allocator.Error || error{
    InvalidKeyMaterial,
};

/// Per-writer AES-256-GCM key material (DDS-Security `master_key_material`).
pub const KeyMaterial = struct {
    master_salt: [32]u8,
    master_sender_key: [32]u8,
    sender_key_id: u32,
    /// Receiver-specific material for origin-authenticated protection.
    receiver_specific_key_id: u32 = 0,
    master_receiver_specific_key: [32]u8 = [_]u8{0} ** 32,
    has_receiver_specific: bool = false,

    pub fn generate(random: std.Random, key_id: u32) KeyMaterial {
        var material: KeyMaterial = .{
            .master_salt = undefined,
            .master_sender_key = undefined,
            .sender_key_id = key_id,
        };
        random.bytes(&material.master_salt);
        random.bytes(&material.master_sender_key);
        // CycloneDDS rejects all-zero key material.
        if (allZero(&material.master_salt)) material.master_salt[0] = 1;
        if (allZero(&material.master_sender_key)) material.master_sender_key[0] = 1;
        return material;
    }

    pub fn toToken(self: *const KeyMaterial) exchange.KeyMaterialAesGcmGmac {
        return .{
            .transformation_kind = keyexchange.aes256_gcm_kind,
            .master_salt = &self.master_salt,
            .sender_key_id = .{
                @intCast((self.sender_key_id >> 24) & 0xff),
                @intCast((self.sender_key_id >> 16) & 0xff),
                @intCast((self.sender_key_id >> 8) & 0xff),
                @intCast(self.sender_key_id & 0xff),
            },
            .master_sender_key = &self.master_sender_key,
            .receiver_specific_key_id = .{
                @intCast((self.receiver_specific_key_id >> 24) & 0xff),
                @intCast((self.receiver_specific_key_id >> 16) & 0xff),
                @intCast((self.receiver_specific_key_id >> 8) & 0xff),
                @intCast(self.receiver_specific_key_id & 0xff),
            },
            .master_receiver_specific_key = if (self.has_receiver_specific)
                &self.master_receiver_specific_key
            else
                &.{},
        };
    }

    /// Attach per-reader origin-authentication material to a token.
    pub fn withReceiver(self: KeyMaterial, receiver: ReceiverMaterial) KeyMaterial {
        var material = self;
        material.receiver_specific_key_id = receiver.key_id;
        material.master_receiver_specific_key = receiver.master_key;
        material.has_receiver_specific = true;
        return material;
    }
};

/// Receiver-specific material handed to one matched remote reader.
pub const ReceiverMaterial = struct {
    key_id: u32,
    master_key: [32]u8,
};

fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn protectionContext(
    material: *const KeyMaterial,
    random: std.Random,
    kind: security.TransformKind,
) security.ProtectionContext {
    // CycloneDDS gives every session a random id; the receiver derives the
    // session key from the id carried in the CryptoHeader IV.
    const session_id = random.int(u32);
    const session_key = security.deriveSessionKey(
        &material.master_sender_key,
        &material.master_salt,
        session_id,
        kind,
    );
    return security.ProtectionContext.init(
        kind,
        material.sender_key_id,
        session_id,
        session_key,
    );
}

/// Writer-side protection state: separate key material for submessage
/// (`metadata_protection`) and payload (`data_protection`) protection, as
/// CycloneDDS generates. A null transform kind disables that direction.
pub const WriterState = struct {
    message: KeyMaterial,
    payload: KeyMaterial,
    message_ctx: ?security.ProtectionContext,
    payload_ctx: ?security.ProtectionContext,

    pub fn init(
        random: std.Random,
        first_key_id: u32,
        message_kind: ?security.TransformKind,
        payload_kind: ?security.TransformKind,
    ) WriterState {
        const message = KeyMaterial.generate(random, first_key_id);
        const payload = KeyMaterial.generate(random, first_key_id + 1);
        return .{
            .message = message,
            .payload = payload,
            .message_ctx = if (message_kind) |kind| protectionContext(&message, random, kind) else null,
            .payload_ctx = if (payload_kind) |kind| protectionContext(&payload, random, kind) else null,
        };
    }

    pub fn deinit(self: *WriterState) void {
        if (self.message_ctx) |*ctx| ctx.deinit();
        if (self.payload_ctx) |*ctx| ctx.deinit();
    }

    pub fn protected(self: *const WriterState) bool {
        return self.message_ctx != null or self.payload_ctx != null;
    }
};

/// Reader-side key material. DDS-Security readers also generate master
/// material (CycloneDDS `register_local_datareader`); it is sent to matched
/// remote writers so they can authenticate origin-specific MACs and so the
/// reader side of the match can be approved.
pub const ReaderState = struct {
    material: KeyMaterial,
    /// Whether this reader's topic requires submessage protection (and thus
    /// reader crypto tokens).
    protected: bool = true,

    pub fn init(random: std.Random, key_id: u32, protected: bool) ReaderState {
        return .{
            .material = KeyMaterial.generate(random, key_id),
            .protected = protected,
        };
    }
};

/// Recover key material from a `DDS:Crypto:AES_GCM_GMAC` token.
pub fn keyMaterialFromToken(token: exchange.KeyMaterialAesGcmGmac) !KeyMaterial {
    const kind = token.transformKind() orelse return error.InvalidKeyMaterial;
    // AES-256-GCM (ENCRYPT) and AES-256-GMAC (SIGN) share 32-byte keys.
    if (kind != 3 and kind != 4) return error.InvalidKeyMaterial;
    if (token.master_salt.len != 32 or token.master_sender_key.len != 32)
        return error.InvalidKeyMaterial;
    var material: KeyMaterial = .{
        .master_salt = undefined,
        .master_sender_key = undefined,
        .sender_key_id = std.mem.readInt(u32, &token.sender_key_id, .big),
    };
    @memcpy(&material.master_salt, token.master_salt);
    @memcpy(&material.master_sender_key, token.master_sender_key);
    if (token.master_receiver_specific_key.len != 0) {
        if (token.master_receiver_specific_key.len != 32) return error.InvalidKeyMaterial;
        @memcpy(
            &material.master_receiver_specific_key,
            token.master_receiver_specific_key,
        );
        material.receiver_specific_key_id =
            std.mem.readInt(u32, &token.receiver_specific_key_id, .big);
        material.has_receiver_specific = material.receiver_specific_key_id != 0;
    }
    return material;
}

fn writeRtpsSubmsgHeader(out: []u8, id: u8, len: usize) void {
    const little = @import("builtin").cpu.arch.endian() == .little;
    out[0] = id;
    out[1] = if (little) security.smflag_endianness else 0;
    std.mem.writeInt(u16, out[2..4], @intCast(len), if (little) .little else .big);
}

fn readRtpsSubmsgHeader(bytes: []const u8) !struct { id: u8, len: usize } {
    if (bytes.len < 4) return error.Truncated;
    const flags = bytes[1];
    const endian: std.builtin.Endian = if ((flags & security.smflag_endianness) != 0) .little else .big;
    return .{ .id = bytes[0], .len = std.mem.readInt(u16, bytes[2..4], endian) };
}

/// Wrap a complete RTPS message in SRTPS_PREFIX/SRTPS_POSTFIX protection.
/// The RTPS header stays clear; the protected body is prefixed with an
/// INFO_SRC submessage carrying the sender identity, as CycloneDDS does.
pub fn encodeRtpsMessage(
    gpa: std.mem.Allocator,
    material: *const KeyMaterial,
    kind: security.TransformKind,
    plain_message: []const u8,
    random: std.Random,
) ![]u8 {
    const wire = @import("../rtps/wire.zig");
    if (plain_message.len < wire.HEADER_SIZE) return error.Truncated;

    var info_buf: std.ArrayList(u8) = .empty;
    defer info_buf.deinit(gpa);
    var ib = try wire.Builder.initSubmessages(gpa, &info_buf, .little);
    try ib.addInfoSrc(types.VENDOR_ID, .{ .bytes = plain_message[8..20].* });

    const body_len = info_buf.items.len + plain_message.len - wire.HEADER_SIZE;
    const body = try gpa.alloc(u8, body_len);
    defer gpa.free(body);
    @memcpy(body[0..info_buf.items.len], info_buf.items);
    @memcpy(body[info_buf.items.len..], plain_message[wire.HEADER_SIZE..]);

    const session_id = random.int(u32);
    const session_key = security.deriveSessionKey(
        &material.master_sender_key,
        &material.master_salt,
        session_id,
        kind,
    );
    var ctx = security.ProtectionContext.init(kind, material.sender_key_id, session_id, session_key);
    defer ctx.deinit();
    const iv = ctx.nextIv();
    const header = security.CryptoHeader{
        .transform_kind = kind,
        .transform_id = material.sender_key_id,
        .iv = iv,
    };

    const encrypted = kind.encrypts();
    const total = wire.HEADER_SIZE + 4 + security.crypto_header_size +
        (if (encrypted) 8 + body_len else body_len) +
        4 + security.crypto_footer_min_size;
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);
    @memcpy(out[0..wire.HEADER_SIZE], plain_message[0..wire.HEADER_SIZE]);
    var pos: usize = wire.HEADER_SIZE;
    writeRtpsSubmsgHeader(out[pos..], security.smid_srtps_prefix, security.crypto_header_size);
    pos += 4;
    header.encode(out[pos..][0..security.crypto_header_size]);
    pos += security.crypto_header_size;

    var tag: [security.hmac_size]u8 = undefined;
    if (encrypted) {
        writeRtpsSubmsgHeader(out[pos..], security.smid_sec_body, 4 + body_len);
        pos += 4;
        std.mem.writeInt(u32, out[pos..][0..4], @intCast(body_len), .big);
        pos += 4;
        ctx.gcm.encrypt(iv, body, out[pos..][0..body_len], &tag);
        pos += body_len;
    } else {
        @memcpy(out[pos..][0..body_len], body);
        pos += body_len;
        tag = ctx.gcm.gmac(iv, body);
    }

    writeRtpsSubmsgHeader(out[pos..], security.smid_srtps_postfix, security.crypto_footer_min_size);
    pos += 4;
    @memcpy(out[pos..][0..security.hmac_size], &tag);
    pos += security.hmac_size;
    std.mem.writeInt(u32, out[pos..][0..4], 0, .big);
    pos += 4;
    std.debug.assert(pos == out.len);
    return out;
}

/// Remove SRTPS protection from a received RTPS message. Returns a complete
/// plain RTPS message (header + INFO_SRC + body).
pub fn decodeRtpsMessage(
    gpa: std.mem.Allocator,
    material: *const KeyMaterial,
    encoded: []const u8,
) ![]u8 {
    const wire = @import("../rtps/wire.zig");
    if (encoded.len < wire.HEADER_SIZE + 4 + security.crypto_header_size) return error.Truncated;
    var pos: usize = wire.HEADER_SIZE;
    const prefix_hdr = try readRtpsSubmsgHeader(encoded[pos..]);
    if (prefix_hdr.id != security.smid_srtps_prefix or prefix_hdr.len < security.crypto_header_size)
        return error.InvalidCryptoHeader;
    const header = try security.CryptoHeader.decode(encoded[pos + 4 ..][0..security.crypto_header_size]);
    pos += 4 + prefix_hdr.len;

    const session_id = security.ivSessionId(&header.iv);
    const session_key = security.deriveSessionKey(
        &material.master_sender_key,
        &material.master_salt,
        session_id,
        header.transform_kind,
    );
    var ctx = security.ProtectionContext.init(header.transform_kind, header.transform_id, session_id, session_key);
    defer ctx.deinit();

    var body: []const u8 = undefined;
    if (header.transform_kind.encrypts()) {
        if (pos + 4 > encoded.len) return error.Truncated;
        const body_hdr = try readRtpsSubmsgHeader(encoded[pos..]);
        if (body_hdr.id != security.smid_sec_body or body_hdr.len < 4) return error.InvalidCryptoHeader;
        const inner = std.mem.readInt(u32, encoded[pos + 4 ..][0..4], .big);
        if (inner > body_hdr.len - 4) return error.InvalidCryptoHeader;
        body = encoded[pos + 8 ..][0..inner];
        pos += 4 + body_hdr.len;
    } else {
        const start = pos;
        while (pos + 4 <= encoded.len) {
            const hdr = try readRtpsSubmsgHeader(encoded[pos..]);
            if (hdr.id == security.smid_srtps_postfix) break;
            if (hdr.len == 0) return error.InvalidCryptoHeader;
            pos += 4 + hdr.len;
            if (pos > encoded.len) return error.Truncated;
        }
        body = encoded[start..pos];
    }

    if (pos + 4 > encoded.len) return error.Truncated;
    const postfix_hdr = try readRtpsSubmsgHeader(encoded[pos..]);
    if (postfix_hdr.id != security.smid_srtps_postfix or postfix_hdr.len < security.crypto_footer_min_size)
        return error.InvalidCryptoHeader;
    const footer = encoded[pos + 4 ..][0..postfix_hdr.len];
    var tag: [security.hmac_size]u8 = undefined;
    @memcpy(&tag, footer[0..security.hmac_size]);
    const receiver_macs = std.mem.readInt(u32, footer[security.hmac_size..][0..4], .big);
    if (receiver_macs != 0) return error.InvalidCryptoHeader;

    const plain = try gpa.alloc(u8, body.len);
    defer gpa.free(plain);
    if (header.transform_kind.encrypts()) {
        ctx.gcm.decrypt(header.iv, body, tag, plain) catch return error.AuthenticationFailed;
    } else {
        const expected = ctx.gcm.gmac(header.iv, body);
        if (!std.crypto.timing_safe.eql([security.hmac_size]u8, expected, tag))
            return error.AuthenticationFailed;
        @memcpy(plain, body);
    }

    const out = try gpa.alloc(u8, wire.HEADER_SIZE + plain.len);
    @memcpy(out[0..wire.HEADER_SIZE], encoded[0..wire.HEADER_SIZE]);
    @memcpy(out[wire.HEADER_SIZE..], plain);
    return out;
}

/// Decode a protected serialized payload whose key material came from a
/// crypto token exchange. The session id is read from the CryptoHeader IV.
pub fn decodePayloadWithKeyMaterial(
    gpa: std.mem.Allocator,
    material: *const KeyMaterial,
    encoded: []const u8,
) ![]u8 {
    const parsed = try security.parsePayload(encoded);
    const session_id = security.ivSessionId(&parsed.header.iv);
    const session_key = security.deriveSessionKey(
        &material.master_sender_key,
        &material.master_salt,
        session_id,
        parsed.header.transform_kind,
    );
    var ctx = security.ProtectionContext.init(
        parsed.header.transform_kind,
        parsed.header.transform_id,
        session_id,
        session_key,
    );
    defer ctx.deinit();
    const out = try gpa.alloc(u8, parsed.body.len);
    errdefer gpa.free(out);
    return security.decodePayloadInto(&ctx, out, encoded);
}

/// Decode a submessage protected with the participant key-exchange material
/// (builtin secure endpoints, sender key id zero).
pub fn decodeVolatileSubmessage(
    gpa: std.mem.Allocator,
    material: *const keyexchange.KeyExchangeMaterial,
    encoded: []const u8,
) !security.DecodedSubmessage {
    const view = KeyMaterial{
        .master_salt = material.master_salt,
        .master_sender_key = material.master_sender_key,
        .sender_key_id = 0,
    };
    return decodeProtectedSubmessage(gpa, &view, encoded, null);
}

/// Build the `DDS:Crypto:AES_GCM_GMAC` token a DataReader sends to a matched
/// remote writer.
pub fn buildDatareaderTokens(
    arena: std.mem.Allocator,
    state: *const ReaderState,
) ![]exchange.DataHolder {
    const tokens = try arena.alloc(exchange.DataHolder, 1);
    tokens[0] = try keyexchange.buildCryptoToken(arena, state.material.toToken());
    return tokens;
}

/// Build the `DDS:Crypto:AES_GCM_GMAC` tokens a DataWriter sends to a
/// matched remote reader: submessage key material first (when enabled),
/// payload key material second (when enabled).
pub fn buildDatawriterTokens(
    arena: std.mem.Allocator,
    state: *const WriterState,
) ![]exchange.DataHolder {
    return buildDatawriterTokensWithReceiver(arena, state, null);
}

/// Build writer tokens, optionally attaching per-reader origin-authentication
/// material to the submessage (metadata) token.
pub fn buildDatawriterTokensWithReceiver(
    arena: std.mem.Allocator,
    state: *const WriterState,
    receiver: ?ReceiverMaterial,
) ![]exchange.DataHolder {
    var count: usize = 0;
    if (state.message_ctx != null) count += 1;
    if (state.payload_ctx != null) count += 1;
    const tokens = try arena.alloc(exchange.DataHolder, count);
    var index: usize = 0;
    if (state.message_ctx != null) {
        const material = if (receiver) |value|
            state.message.withReceiver(value)
        else
            state.message;
        tokens[index] = try keyexchange.buildCryptoToken(arena, material.toToken());
        index += 1;
    }
    if (state.payload_ctx != null) {
        tokens[index] = try keyexchange.buildCryptoToken(arena, state.payload.toToken());
        index += 1;
    }
    return tokens;
}

/// Serialize a crypto exchange GenericMessage with the CDR encapsulation
/// header used by the builtin secure writers (CycloneDDS pserop serdata).
pub fn buildExchangePayload(
    gpa: std.mem.Allocator,
    local_prefix: types.GuidPrefix,
    peer_prefix: types.GuidPrefix,
    sn: i64,
    source_endpoint: types.Guid,
    destination_endpoint: types.Guid,
    class_id: []const u8,
    tokens: []const exchange.DataHolder,
) ![]u8 {
    const message = exchange.GenericMessage{
        .message_identity = .{
            .source_guid = .{
                .prefix = local_prefix.bytes,
                .entity_id = volatile_secure_writer,
            },
            .sequence_number = sn,
        },
        .destination_participant_guid = .{
            .prefix = peer_prefix.bytes,
            .entity_id = 0x000001c1,
        },
        .destination_endpoint_guid = .{
            .prefix = destination_endpoint.prefix.bytes,
            .entity_id = destination_endpoint.entity.toU32(),
        },
        .source_endpoint_guid = .{
            .prefix = source_endpoint.prefix.bytes,
            .entity_id = source_endpoint.entity.toU32(),
        },
        .message_class_id = class_id,
        .message_data = tokens,
    };
    const raw = try exchange.encodeGenericMessage(gpa, message);
    defer gpa.free(raw);
    const padded = std.mem.alignForward(usize, raw.len, 4);
    const out = try gpa.alloc(u8, 4 + padded);
    out[0] = 0x00;
    out[1] = 0x01; // CDR_LE
    out[2] = 0x00;
    out[3] = 0x00;
    @memcpy(out[4..][0..raw.len], raw);
    @memset(out[4 + raw.len ..], 0);
    return out;
}

/// Build the plain DATA submessage that carries a crypto exchange payload on
/// the builtin volatile secure writer. Returns bytes starting at the
/// submessage header (no RTPS header).
pub fn buildVolatileDataSubmessage(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    sn: i64,
    payload: []const u8,
) ![]const u8 {
    const wire = @import("../rtps/wire.zig");
    var builder = try wire.Builder.initSubmessages(gpa, buf, .little);
    try builder.addData(
        types.EntityId.fromU32(volatile_secure_reader),
        types.EntityId.fromU32(volatile_secure_writer),
        types.SequenceNumber.fromI64(sn),
        null,
        payload,
        false,
    );
    return buf.items;
}

/// Protect a submessage with arbitrary endpoint key material. The session id
/// is random; the receiver derives the session key from the CryptoHeader.
pub fn protectWithKeyMaterial(
    gpa: std.mem.Allocator,
    material: *const KeyMaterial,
    plain_submessage: []const u8,
    random: std.Random,
) ![]u8 {
    const session_id = random.int(u32);
    const session_key = security.deriveSessionKey(
        &material.master_sender_key,
        &material.master_salt,
        session_id,
        .aes256_gcm,
    );
    var ctx = security.ProtectionContext.init(
        .aes256_gcm,
        material.sender_key_id,
        session_id,
        session_key,
    );
    defer ctx.deinit();
    return security.encodeSubmessage(&ctx, gpa, plain_submessage, &.{});
}

/// Protect a submessage with arbitrary endpoint key material and an optional
/// receiver-specific MAC (origin authentication).
pub fn protectWithKeyMaterialAndReceiver(
    gpa: std.mem.Allocator,
    material: *const KeyMaterial,
    receiver: ?ReceiverMaterial,
    plain_submessage: []const u8,
    random: std.Random,
) ![]u8 {
    const session_id = random.int(u32);
    const session_key = security.deriveSessionKey(
        &material.master_sender_key,
        &material.master_salt,
        session_id,
        .aes256_gcm,
    );
    var ctx = security.ProtectionContext.init(
        .aes256_gcm,
        material.sender_key_id,
        session_id,
        session_key,
    );
    defer ctx.deinit();
    var receiver_key: ?security.ReceiverKey = null;
    if (receiver) |value| {
        receiver_key = .{
            .key_id = value.key_id,
            .key = security.deriveReceiverKey(
                &value.master_key,
                &material.master_salt,
                session_id,
                .aes256_gcm,
            ),
        };
    }
    const receiver_keys: []const security.ReceiverKey = if (receiver_key) |key| &.{key} else &.{};
    return security.encodeSubmessage(&ctx, gpa, plain_submessage, receiver_keys);
}

/// Protect a submessage with the participant key-exchange material. The
/// builtin volatile secure endpoints use the P2P material with sender key id
/// zero (CycloneDDS `is_builtin_participant_volatile_message_secure_writer`).
pub fn protectVolatileSubmessage(
    gpa: std.mem.Allocator,
    material: *const keyexchange.KeyExchangeMaterial,
    plain_submessage: []const u8,
    random: std.Random,
) ![]u8 {
    const view = KeyMaterial{
        .master_salt = material.master_salt,
        .master_sender_key = material.master_sender_key,
        .sender_key_id = 0,
    };
    return protectWithKeyMaterial(gpa, &view, plain_submessage, random);
}

/// Decode a protected submessage whose key material came from a crypto token
/// exchange. The session id is read from the CryptoHeader IV.
pub fn decodeProtectedSubmessage(
    gpa: std.mem.Allocator,
    material: *const KeyMaterial,
    encoded: []const u8,
    receiver_key: ?security.ReceiverKey,
) !security.DecodedSubmessage {
    if (encoded.len < 4 + security.crypto_header_size) return error.Truncated;
    const header = try security.CryptoHeader.decode(encoded[4..][0..security.crypto_header_size]);
    const session_id = security.ivSessionId(&header.iv);
    const session_key = security.deriveSessionKey(
        &material.master_sender_key,
        &material.master_salt,
        session_id,
        header.transform_kind,
    );
    var ctx = security.ProtectionContext.init(
        header.transform_kind,
        header.transform_id,
        session_id,
        session_key,
    );
    defer ctx.deinit();
    return security.decodeSubmessage(&ctx, gpa, encoded, receiver_key);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testRandom() std.Random.DefaultPrng {
    return std.Random.DefaultPrng.init(0x53454355524954);
}

test "security endpoint: key material token uses the CycloneDDS layout" {
    var prng = testRandom();
    const material = KeyMaterial.generate(prng.random(), 0x11223344);
    const token = material.toToken();
    try testing.expectEqual(@as(u32, 4), token.transformKind().?);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x11, 0x22, 0x33, 0x44 }, &token.sender_key_id);
    try testing.expectEqual(@as(usize, 32), token.master_salt.len);
    try testing.expectEqual(@as(usize, 32), token.master_sender_key.len);
    try testing.expectEqual(@as(usize, 0), token.master_receiver_specific_key.len);
}

test "security endpoint: writer tokens round-trip through the crypto token codec" {
    var prng = testRandom();
    var state = WriterState.init(prng.random(), 7, .aes256_gcm, .aes256_gcm);
    defer state.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tokens = try buildDatawriterTokens(arena, &state);
    try testing.expectEqual(@as(usize, 2), tokens.len);

    const encoded = try exchange.encodeDataHolder(testing.allocator, tokens[0], .little);
    defer testing.allocator.free(encoded);
    var decode_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer decode_arena.deinit();
    const decoded = try exchange.decodeDataHolder(decode_arena.allocator(), encoded, .little);
    const parsed = try keyexchange.parseCryptoToken(decoded);
    try testing.expectEqual(@as(u32, 4), parsed.transformKind().?);
    try testing.expectEqualSlices(u8, &state.message.master_salt, parsed.master_salt);
    try testing.expectEqualSlices(u8, &state.message.master_sender_key, parsed.master_sender_key);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 7 }, &parsed.sender_key_id);
}

test "security endpoint: protected volatile submessage decrypts with participant material" {
    const material: keyexchange.KeyExchangeMaterial = .{
        .master_salt = [_]u8{0x11} ** 32,
        .master_sender_key = [_]u8{0x22} ** 32,
    };
    var prng = testRandom();
    const plain = [_]u8{ 0x15, 0x05, 0x28, 0x00, 0x00, 0x00, 0x00, 0x00 };
    const protected = try protectVolatileSubmessage(testing.allocator, &material, &plain, prng.random());
    defer testing.allocator.free(protected);

    // Recover the session id from the CryptoHeader and decode with the same
    // participant material, as a remote volatile secure reader does.
    const header = try security.CryptoHeader.decode(protected[4..][0..security.crypto_header_size]);
    const session_id = security.ivSessionId(&header.iv);
    const session_key = security.deriveSessionKey(
        &material.master_sender_key,
        &material.master_salt,
        session_id,
        .aes256_gcm,
    );
    var ctx = security.ProtectionContext.init(.aes256_gcm, 0, session_id, session_key);
    defer ctx.deinit();
    const decoded = try security.decodeSubmessage(&ctx, testing.allocator, protected, null);
    defer testing.allocator.free(decoded.plaintext);
    try testing.expectEqualSlices(u8, &plain, decoded.plaintext);
}

test "security endpoint: reader tokens round-trip and decode to key material" {
    var prng = testRandom();
    const state = ReaderState.init(prng.random(), 11, true);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tokens = try buildDatareaderTokens(arena, &state);
    try testing.expectEqual(@as(usize, 1), tokens.len);
    const parsed = try keyexchange.parseCryptoToken(tokens[0]);
    const material = try keyMaterialFromToken(parsed);
    try testing.expectEqualSlices(u8, &state.material.master_salt, &material.master_salt);
    try testing.expectEqualSlices(u8, &state.material.master_sender_key, &material.master_sender_key);
    try testing.expectEqual(@as(u32, 11), material.sender_key_id);
}

test "security endpoint: protected submessage with endpoint key material decodes" {
    var prng = testRandom();
    const material = KeyMaterial.generate(prng.random(), 21);
    const plain = [_]u8{ 0x06, 0x01, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00 };
    const protected = try protectWithKeyMaterial(testing.allocator, &material, &plain, prng.random());
    defer testing.allocator.free(protected);

    const decoded = try decodeProtectedSubmessage(testing.allocator, &material, protected, null);
    defer testing.allocator.free(decoded.plaintext);
    try testing.expectEqualSlices(u8, &plain, decoded.plaintext);

    var other = KeyMaterial.generate(prng.random(), 22);
    other.master_sender_key = material.master_sender_key;
    other.master_salt = material.master_salt;
    other.master_salt[0] ^= 0xff;
    try testing.expectError(
        error.AuthenticationFailed,
        decodeProtectedSubmessage(testing.allocator, &other, protected, null),
    );
}

test "security endpoint: RTPS message protection round-trips (GCM and GMAC)" {
    var prng = testRandom();
    const material = KeyMaterial.generate(prng.random(), 31);
    // Minimal RTPS message: header + INFO_TS submessage.
    const plain = [_]u8{
        0x52, 0x54, 0x50, 0x53, 0x02, 0x03, 0x5a, 0x5a, // magic/version/vendor
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
        0x09, 0x0a, 0x0b, 0x0c, 0x09, 0x01, 0x08, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };
    inline for (.{ security.TransformKind.aes256_gcm, security.TransformKind.aes256_gmac }) |kind| {
        const encoded = try encodeRtpsMessage(testing.allocator, &material, kind, &plain, prng.random());
        defer testing.allocator.free(encoded);
        try testing.expectEqualSlices(u8, plain[0..20], encoded[0..20]);
        const decoded = try decodeRtpsMessage(testing.allocator, &material, encoded);
        defer testing.allocator.free(decoded);
        // Header + INFO_SRC (24) + original body.
        try testing.expectEqual(plain.len + 24, decoded.len);
        try testing.expectEqualSlices(u8, plain[0..20], decoded[0..20]);
        try testing.expectEqualSlices(u8, plain[20..], decoded[44..]);
        // The inner INFO_SRC carries the source prefix.
        try testing.expectEqual(@as(u8, 0x0c), decoded[20]);
        try testing.expectEqualSlices(u8, plain[8..20], decoded[32..44]);

        var tampered = try testing.allocator.dupe(u8, encoded);
        defer testing.allocator.free(tampered);
        tampered[tampered.len - 8] ^= 1;
        try testing.expectError(
            error.AuthenticationFailed,
            decodeRtpsMessage(testing.allocator, &material, tampered),
        );
    }
}

test "security endpoint: crypto exchange payload carries both endpoint guids" {
    var prng = testRandom();
    var state = WriterState.init(prng.random(), 1, .aes256_gcm, .aes256_gcm);
    defer state.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tokens = try buildDatawriterTokens(arena, &state);

    const local_prefix = types.GuidPrefix{ .bytes = .{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c } };
    const peer_prefix = types.GuidPrefix{ .bytes = .{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c } };
    const writer_guid = types.Guid.init(local_prefix, types.EntityId.fromU32(0x00000103));
    const reader_guid = types.Guid.init(peer_prefix, types.EntityId.fromU32(0x00000204));

    const payload = try buildExchangePayload(
        testing.allocator,
        local_prefix,
        peer_prefix,
        3,
        writer_guid,
        reader_guid,
        datawriter_tokens_class_id,
        tokens,
    );
    defer testing.allocator.free(payload);
    try testing.expectEqual(@as(usize, 0), payload.len % 4);

    const decoded = try exchange.decodeGenericMessage(arena, payload[4..], .little);
    try testing.expectEqualStrings(datawriter_tokens_class_id, decoded.message_class_id);
    try testing.expectEqual(@as(usize, 2), decoded.message_data.len);
    try testing.expectEqual(@as(u32, 0xff0202c3), decoded.message_identity.source_guid.entity_id);
    try testing.expectEqual(@as(u32, 0x00000103), decoded.source_endpoint_guid.entity_id);
    try testing.expectEqual(@as(u32, 0x00000204), decoded.destination_endpoint_guid.entity_id);
}

test "security endpoint: origin-authenticated submessage round trip" {
    var prng = std.Random.DefaultPrng.init(0x4f524947);
    const material = KeyMaterial.generate(prng.random(), 7);
    var receiver = ReceiverMaterial{
        .key_id = 9,
        .master_key = undefined,
    };
    prng.random().bytes(&receiver.master_key);
    const plain = "plain-submessage";
    const encoded = try protectWithKeyMaterialAndReceiver(
        testing.allocator,
        &material,
        receiver,
        plain,
        prng.random(),
    );
    defer testing.allocator.free(encoded);

    const header = try security.CryptoHeader.decode(
        encoded[4..][0..security.crypto_header_size],
    );
    const session_id = security.ivSessionId(&header.iv);
    const receiver_key = security.ReceiverKey{
        .key_id = receiver.key_id,
        .key = security.deriveReceiverKey(
            &receiver.master_key,
            &material.master_salt,
            session_id,
            header.transform_kind,
        ),
    };
    const decoded = try decodeProtectedSubmessage(
        testing.allocator,
        &material,
        encoded,
        receiver_key,
    );
    defer testing.allocator.free(decoded.plaintext);
    try testing.expectEqualStrings(plain, decoded.plaintext);
}
