//! DDS Security (OMG DDS-Security 1.1) builtin cryptographic plugin
//! primitives and wire codecs.
//!
//! Scope: the cryptographic operations and RTPS encodings that the builtin
//! plugin performs once key material has been exchanged. Key exchange
//! (authentication handshake), access control, and governance/permissions
//! document parsing are outside this module.
//!
//! Implemented, byte-compatible with Cyclone DDS 0.10.5's
//! `libdds_security_crypto`:
//!
//!  * session key derivation: `HMAC-SHA256(master_key, "SessionKey" ||
//!    master_salt || BE32(session_id))` truncated to the key size, and the
//!    receiver-specific variant prefixed `"SessionReceiverKey"`
//!  * AES-128/256-GCM payload encryption, 12-byte IV
//!    (BE32 session id || BE64 init vector suffix), 16-byte tag
//!  * AES-128/256-GMAC authentication-only protection
//!  * CryptoHeader/CryptoFooter layout used for serialized payload
//!    protection (`encode_serialized_payload`)
//!  * SEC_PREFIX/SEC_BODY/SEC_POSTFIX submessage protection, including
//!    receiver-specific MACs
//!
//! The oracle tests at the bottom of this file carry vectors produced by the
//! installed Cyclone plugin (see `tests` for the exact inputs), so the Zig
//! implementation is pinned to the reference behavior rather than to
//! self-generated expectations.

const std = @import("std");
const vail = @import("vail");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const Error = error{
    AuthenticationFailed,
    BufferTooSmall,
    InvalidCryptoHeader,
    Truncated,
};

/// DDS-Security key material is always 32 bytes; AES-128 uses its prefix.
pub const master_key_size = 32;
pub const key_size_max = 32;
pub const hmac_size = 16;
pub const session_id_size = 4;
pub const iv_suffix_size = 8;
pub const iv_size = session_id_size + iv_suffix_size;
pub const cipher_block_size = 16;
pub const transform_identifier_size = 8;
/// CryptoTransformIdentifier + InitVector.
pub const crypto_header_size = transform_identifier_size + iv_size;
/// Common MAC + receiver-specific MAC sequence length.
pub const crypto_footer_min_size = hmac_size + 4;
/// Receiver MAC key id + MAC.
pub const receiver_mac_size = 4 + hmac_size;

/// RTPS submessage ids (RTPS 2.5 §9.6.3 / DDS-Security §9.5.3).
pub const smid_sec_body: u8 = 0x30;
pub const smid_sec_prefix: u8 = 0x31;
pub const smid_sec_postfix: u8 = 0x32;
pub const smid_srtps_prefix: u8 = 0x33;
pub const smid_srtps_postfix: u8 = 0x34;
pub const smflag_endianness: u8 = 0x01;

/// DDS-Security CryptoTransformKind (dds_security_types.h).
pub const TransformKind = enum(u32) {
    aes128_gmac = 1,
    aes128_gcm = 2,
    aes256_gmac = 3,
    aes256_gcm = 4,

    pub fn fromWire(value: u32) ?TransformKind {
        return std.enums.fromInt(TransformKind, value);
    }

    pub fn keyBytes(self: TransformKind) usize {
        return switch (self) {
            .aes128_gmac, .aes128_gcm => 16,
            .aes256_gmac, .aes256_gcm => 32,
        };
    }

    /// GCM kinds encrypt; GMAC kinds only authenticate.
    pub fn encrypts(self: TransformKind) bool {
        return self == .aes128_gcm or self == .aes256_gcm;
    }
};

/// A derived session key; only `len` bytes are meaningful.
pub const SessionKey = struct {
    bytes: [key_size_max]u8 = [_]u8{0} ** key_size_max,
    len: u8 = 0,

    pub fn slice(self: *const SessionKey) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eql(a: *const SessionKey, b: *const SessionKey) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }
};

/// Derive the sender session key for a remote writer/reader crypto handle.
pub fn deriveSessionKey(
    master_key: *const [master_key_size]u8,
    master_salt: *const [master_key_size]u8,
    session_id: u32,
    kind: TransformKind,
) SessionKey {
    return deriveKey("SessionKey", master_key, master_salt, session_id, kind);
}

/// Derive the receiver-specific key used for origin-authenticated MACs.
pub fn deriveReceiverKey(
    master_key: *const [master_key_size]u8,
    master_salt: *const [master_key_size]u8,
    session_id: u32,
    kind: TransformKind,
) SessionKey {
    return deriveKey("SessionReceiverKey", master_key, master_salt, session_id, kind);
}

fn deriveKey(
    comptime prefix: []const u8,
    master_key: *const [master_key_size]u8,
    master_salt: *const [master_key_size]u8,
    session_id: u32,
    kind: TransformKind,
) SessionKey {
    const key_bytes = kind.keyBytes();
    var msg: [prefix.len + key_size_max + session_id_size]u8 = undefined;
    @memcpy(msg[0..prefix.len], prefix);
    @memcpy(msg[prefix.len..][0..key_bytes], master_salt[0..key_bytes]);
    std.mem.writeInt(u32, msg[prefix.len + key_bytes ..][0..4], session_id, .big);

    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, msg[0 .. prefix.len + key_bytes + session_id_size], master_key[0..key_bytes]);

    var key: SessionKey = .{ .len = @intCast(key_bytes) };
    @memcpy(key.bytes[0..key_bytes], mac[0..key_bytes]);
    return key;
}

/// Build the GCM IV: BE32(session_id) || BE64(init_vector_suffix).
pub fn makeIv(session_id: u32, init_vector_suffix: u64) [iv_size]u8 {
    var iv: [iv_size]u8 = undefined;
    std.mem.writeInt(u32, iv[0..session_id_size], session_id, .big);
    std.mem.writeInt(u64, iv[session_id_size..][0..iv_suffix_size], init_vector_suffix, .big);
    return iv;
}

pub fn ivSessionId(iv: *const [iv_size]u8) u32 {
    return std.mem.readInt(u32, iv[0..session_id_size], .big);
}

pub fn ivSuffix(iv: *const [iv_size]u8) u64 {
    return std.mem.readInt(u64, iv[session_id_size..][0..iv_suffix_size], .big);
}

fn checkKey(key: []const u8) void {
    std.debug.assert(key.len == 16 or key.len == 32);
}

/// Reusable AES-GCM context backed by vail. A DDS-Security session key
/// protects many messages, so the AES key schedule and GHASH table are
/// prepared once instead of once per message.
pub const GcmContext = union(enum) {
    aes_128: vail.crypto.aes_gcm.Aes128Gcm,
    aes_256: vail.crypto.aes_gcm.Aes256Gcm,

    pub fn init(key: []const u8) GcmContext {
        checkKey(key);
        return switch (key.len) {
            16 => .{ .aes_128 = vail.crypto.aes_gcm.Aes128Gcm.init(key[0..16].*) },
            32 => .{ .aes_256 = vail.crypto.aes_gcm.Aes256Gcm.init(key[0..32].*) },
            else => unreachable,
        };
    }

    pub fn deinit(self: *GcmContext) void {
        switch (self.*) {
            .aes_128 => |*context| context.deinit(),
            .aes_256 => |*context| context.deinit(),
        }
    }

    pub fn encrypt(
        self: *const GcmContext,
        iv: [iv_size]u8,
        plaintext: []const u8,
        ciphertext: []u8,
        tag: *[hmac_size]u8,
    ) void {
        std.debug.assert(ciphertext.len == plaintext.len);
        switch (self.*) {
            .aes_128 => |*context| context.encrypt(ciphertext, tag, plaintext, "", iv),
            .aes_256 => |*context| context.encrypt(ciphertext, tag, plaintext, "", iv),
        }
    }

    pub fn decrypt(
        self: *const GcmContext,
        iv: [iv_size]u8,
        ciphertext: []const u8,
        tag: [hmac_size]u8,
        plaintext: []u8,
    ) Error!void {
        std.debug.assert(plaintext.len == ciphertext.len);
        switch (self.*) {
            .aes_128 => |*context| context.decrypt(plaintext, ciphertext, tag, "", iv) catch return error.AuthenticationFailed,
            .aes_256 => |*context| context.decrypt(plaintext, ciphertext, tag, "", iv) catch return error.AuthenticationFailed,
        }
    }

    /// AES-GMAC: GCM tag over `data` treated as associated data, matching
    /// `crypto_cipher_encrypt_data(..., outpdata = NULL)`.
    pub fn gmac(self: *const GcmContext, iv: [iv_size]u8, data: []const u8) [hmac_size]u8 {
        var empty: [0]u8 = .{};
        var tag: [hmac_size]u8 = undefined;
        switch (self.*) {
            .aes_128 => |*context| context.encrypt(&empty, &tag, "", data, iv),
            .aes_256 => |*context| context.encrypt(&empty, &tag, "", data, iv),
        }
        return tag;
    }
};

/// AES-GCM encryption of `plaintext`; `ciphertext` must be the same length.
/// This is the exact primitive behind Cyclone's `crypto_cipher_encrypt_data`.
/// Prefer a long-lived `GcmContext` on hot paths.
pub fn encrypt(
    key: []const u8,
    iv: [iv_size]u8,
    plaintext: []const u8,
    ciphertext: []u8,
    tag: *[hmac_size]u8,
) void {
    var gcm = GcmContext.init(key);
    defer gcm.deinit();
    gcm.encrypt(iv, plaintext, ciphertext, tag);
}

/// AES-GCM decryption and tag verification.
pub fn decrypt(
    key: []const u8,
    iv: [iv_size]u8,
    ciphertext: []const u8,
    tag: [hmac_size]u8,
    plaintext: []u8,
) Error!void {
    var gcm = GcmContext.init(key);
    defer gcm.deinit();
    return gcm.decrypt(iv, ciphertext, tag, plaintext);
}

/// AES-GMAC: GCM tag over `data` treated as associated data, matching
/// `crypto_cipher_encrypt_data(..., outpdata = NULL)`.
pub fn gmac(key: []const u8, iv: [iv_size]u8, data: []const u8) [hmac_size]u8 {
    var gcm = GcmContext.init(key);
    defer gcm.deinit();
    return gcm.gmac(iv, data);
}

/// CryptoTransformIdentifier + InitVector, as it appears in a CryptoHeader.
pub const CryptoHeader = struct {
    transform_kind: TransformKind,
    transform_id: u32,
    iv: [iv_size]u8,

    pub fn encode(self: CryptoHeader, out: *[crypto_header_size]u8) void {
        std.mem.writeInt(u32, out[0..4], @intFromEnum(self.transform_kind), .big);
        std.mem.writeInt(u32, out[4..8], self.transform_id, .big);
        @memcpy(out[8..][0..iv_size], &self.iv);
    }

    pub fn decode(bytes: *const [crypto_header_size]u8) Error!CryptoHeader {
        const kind_raw = std.mem.readInt(u32, bytes[0..4], .big);
        const kind = TransformKind.fromWire(kind_raw) orelse return error.InvalidCryptoHeader;
        var iv: [iv_size]u8 = undefined;
        @memcpy(&iv, bytes[8..][0..iv_size]);
        return .{
            .transform_kind = kind,
            .transform_id = std.mem.readInt(u32, bytes[4..8], .big),
            .iv = iv,
        };
    }

    pub fn sessionId(self: *const CryptoHeader) u32 {
        return ivSessionId(&self.iv);
    }
};

/// A receiver-specific MAC entry in the CryptoFooter.
pub const ReceiverMac = struct {
    key_id: u32,
    mac: [hmac_size]u8,
};

/// Key material for one remote reader that requires origin authentication.
pub const ReceiverKey = struct {
    key_id: u32,
    key: SessionKey,
};

/// Per-writer cryptographic state for outgoing protected messages. The
/// initial IV suffix and session id come from the exchanged key material;
/// Cyclone increments the suffix before protecting each message.
pub const ProtectionContext = struct {
    kind: TransformKind,
    transform_id: u32,
    session_id: u32,
    session_key: SessionKey,
    iv_suffix: u64 = 0,
    /// SEC_PREFIX for submessage protection; SRTPS_PREFIX for RTPS messages.
    prefix_smid: u8 = smid_sec_prefix,
    postfix_smid: u8 = smid_sec_postfix,
    /// Prepared AES-GCM state for this session key.
    gcm: GcmContext,

    pub fn init(
        kind: TransformKind,
        transform_id: u32,
        session_id: u32,
        session_key: SessionKey,
    ) ProtectionContext {
        return .{
            .kind = kind,
            .transform_id = transform_id,
            .session_id = session_id,
            .session_key = session_key,
            .gcm = GcmContext.init(session_key.slice()),
        };
    }

    pub fn deinit(self: *ProtectionContext) void {
        self.gcm.deinit();
    }

    pub fn nextIv(self: *ProtectionContext) [iv_size]u8 {
        self.iv_suffix +%= 1;
        return makeIv(self.session_id, self.iv_suffix);
    }
};

// ---------------------------------------------------------------------------
// Serialized payload protection (CryptoHeader || CryptoContent || CryptoFooter)
// ---------------------------------------------------------------------------

/// Size of a protected payload for `plaintext_len` bytes of input.
pub fn payloadLen(plaintext_len: usize, kind: TransformKind) usize {
    return crypto_header_size +
        (if (kind.encrypts()) @as(usize, 4) else 0) +
        plaintext_len +
        crypto_footer_min_size;
}

/// Encrypt (or sign) a serialized payload into caller-owned storage,
/// mirroring `encode_serialized_payload`: the GCM tag is stored as the common
/// MAC in the CryptoFooter, never appended to the content.
pub fn encodePayloadInto(
    ctx: *ProtectionContext,
    out: []u8,
    plaintext: []const u8,
) Error![]u8 {
    const needed = payloadLen(plaintext.len, ctx.kind);
    if (out.len < needed) return error.BufferTooSmall;
    const encoded = out[0..needed];

    const iv = ctx.nextIv();
    const header = CryptoHeader{
        .transform_kind = ctx.kind,
        .transform_id = ctx.transform_id,
        .iv = iv,
    };
    header.encode(encoded[0..crypto_header_size]);

    var pos: usize = crypto_header_size;
    var tag: [hmac_size]u8 = undefined;
    if (ctx.kind.encrypts()) {
        std.mem.writeInt(u32, encoded[pos..][0..4], @intCast(plaintext.len), .big);
        pos += 4;
        ctx.gcm.encrypt(iv, plaintext, encoded[pos..][0..plaintext.len], &tag);
        pos += plaintext.len;
    } else {
        @memcpy(encoded[pos..][0..plaintext.len], plaintext);
        pos += plaintext.len;
        tag = ctx.gcm.gmac(iv, plaintext);
    }
    @memcpy(encoded[pos..][0..hmac_size], &tag);
    pos += hmac_size;
    std.mem.writeInt(u32, encoded[pos..][0..4], 0, .big);
    pos += 4;
    std.debug.assert(pos == encoded.len);
    return encoded;
}

/// Allocating convenience wrapper around `encodePayloadInto`.
pub fn encodePayload(
    ctx: *ProtectionContext,
    gpa: std.mem.Allocator,
    plaintext: []const u8,
) ![]u8 {
    const out = try gpa.alloc(u8, payloadLen(plaintext.len, ctx.kind));
    errdefer gpa.free(out);
    return encodePayloadInto(ctx, out, plaintext);
}

pub const ParsedPayload = struct {
    header: CryptoHeader,
    /// Ciphertext when the transform encrypts, plaintext when it only signs.
    body: []const u8,
    common_mac: [hmac_size]u8,
    receiver_mac_count: u32,
    /// `receiver_mac_count` entries of `receiver_mac_size` bytes each.
    receiver_macs: []const u8,
};

/// Parse the CryptoHeader/CryptoContent/CryptoFooter framing without
/// verifying anything.
pub fn parsePayload(encoded: []const u8) Error!ParsedPayload {
    if (encoded.len < crypto_header_size + crypto_footer_min_size) return error.Truncated;
    const header = try CryptoHeader.decode(encoded[0..crypto_header_size]);

    var pos: usize = crypto_header_size;
    var body_len: usize = undefined;
    if (header.transform_kind.encrypts()) {
        if (encoded.len < pos + 4 + crypto_footer_min_size) return error.Truncated;
        body_len = std.mem.readInt(u32, encoded[pos..][0..4], .big);
        pos += 4;
        if (body_len > encoded.len - pos - crypto_footer_min_size) return error.Truncated;
    } else {
        body_len = encoded.len - pos - crypto_footer_min_size;
    }
    const body = encoded[pos..][0..body_len];
    pos += body_len;

    var common_mac: [hmac_size]u8 = undefined;
    @memcpy(&common_mac, encoded[pos..][0..hmac_size]);
    pos += hmac_size;

    const count = std.mem.readInt(u32, encoded[pos..][0..4], .big);
    pos += 4;
    const available = encoded.len - pos;
    if (count > available / receiver_mac_size) return error.Truncated;

    return .{
        .header = header,
        .body = body,
        .common_mac = common_mac,
        .receiver_mac_count = count,
        .receiver_macs = encoded[pos..][0 .. @as(usize, count) * receiver_mac_size],
    };
}

/// Verify and decrypt a protected payload into caller-owned storage.
/// The transform kind in the CryptoHeader must match this context.
pub fn decodePayloadInto(
    ctx: *const ProtectionContext,
    out: []u8,
    encoded: []const u8,
) Error![]u8 {
    const parsed = try parsePayload(encoded);
    if (parsed.header.transform_kind != ctx.kind) return error.InvalidCryptoHeader;
    if (parsed.receiver_mac_count != 0) return error.InvalidCryptoHeader;
    if (out.len < parsed.body.len) return error.BufferTooSmall;
    const plaintext = out[0..parsed.body.len];

    if (ctx.kind.encrypts()) {
        try ctx.gcm.decrypt(parsed.header.iv, parsed.body, parsed.common_mac, plaintext);
    } else {
        const expected = ctx.gcm.gmac(parsed.header.iv, parsed.body);
        if (!std.crypto.timing_safe.eql([hmac_size]u8, expected, parsed.common_mac))
            return error.AuthenticationFailed;
        @memcpy(plaintext, parsed.body);
    }
    return plaintext;
}

/// Allocating convenience wrapper around `decodePayloadInto`.
pub fn decodePayload(
    ctx: *const ProtectionContext,
    gpa: std.mem.Allocator,
    encoded: []const u8,
) ![]u8 {
    const parsed = try parsePayload(encoded);
    const out = try gpa.alloc(u8, parsed.body.len);
    errdefer gpa.free(out);
    return decodePayloadInto(ctx, out, encoded);
}

// ---------------------------------------------------------------------------
// Submessage protection (SEC_PREFIX || SEC_BODY || SEC_POSTFIX)
// ---------------------------------------------------------------------------

const SubmessageHeader = struct {
    id: u8,
    flags: u8,
    length: usize,
};

fn parseSubmessageHeader(bytes: []const u8, expected_id: ?u8) Error!SubmessageHeader {
    if (bytes.len < 4) return error.Truncated;
    const id = bytes[0];
    if (expected_id) |want| {
        if (id != want) return error.InvalidCryptoHeader;
    }
    const flags = bytes[1];
    const endian: std.builtin.Endian = if ((flags & smflag_endianness) != 0) .little else .big;
    const length = std.mem.readInt(u16, bytes[2..4], endian);
    if (length % 4 != 0) return error.InvalidCryptoHeader;
    if (length > bytes.len - 4) return error.Truncated;
    return .{ .id = id, .flags = flags, .length = length };
}

fn writeSubmessageHeader(out: []u8, id: u8, payload_len: usize) void {
    const native_is_little = @import("builtin").cpu.arch.endian() == .little;
    out[0] = id;
    out[1] = if (native_is_little) smflag_endianness else 0;
    std.mem.writeInt(u16, out[2..4], @intCast(payload_len), if (native_is_little) .little else .big);
}

/// Size of a protected submessage for `plain_len` input bytes.
pub fn submessageLen(plain_len: usize, kind: TransformKind, receiver_mac_count: usize) usize {
    return 4 + crypto_header_size +
        (if (kind.encrypts()) @as(usize, 8) else 0) +
        plain_len +
        4 + crypto_footer_min_size +
        receiver_mac_count * receiver_mac_size;
}

/// Protect a complete RTPS submessage (header included), mirroring
/// `encode_datawriter_submessage`/`encode_datareader_submessage`.
pub fn encodeSubmessage(
    ctx: *ProtectionContext,
    gpa: std.mem.Allocator,
    plain_submsg: []const u8,
    receiver_keys: []const ReceiverKey,
) ![]u8 {
    const out = try gpa.alloc(u8, submessageLen(plain_submsg.len, ctx.kind, receiver_keys.len));
    errdefer gpa.free(out);

    const iv = ctx.nextIv();
    const header = CryptoHeader{
        .transform_kind = ctx.kind,
        .transform_id = ctx.transform_id,
        .iv = iv,
    };

    var pos: usize = 0;
    writeSubmessageHeader(out[pos..], ctx.prefix_smid, crypto_header_size);
    pos += 4;
    header.encode(out[pos..][0..crypto_header_size]);
    pos += crypto_header_size;

    var tag: [hmac_size]u8 = undefined;
    if (ctx.kind.encrypts()) {
        writeSubmessageHeader(out[pos..], smid_sec_body, 4 + plain_submsg.len);
        pos += 4;
        std.mem.writeInt(u32, out[pos..][0..4], @intCast(plain_submsg.len), .big);
        pos += 4;
        ctx.gcm.encrypt(iv, plain_submsg, out[pos..][0..plain_submsg.len], &tag);
        pos += plain_submsg.len;
    } else {
        @memcpy(out[pos..][0..plain_submsg.len], plain_submsg);
        pos += plain_submsg.len;
        tag = ctx.gcm.gmac(iv, plain_submsg);
    }

    writeSubmessageHeader(out[pos..], ctx.postfix_smid, crypto_footer_min_size + receiver_keys.len * receiver_mac_size);
    pos += 4;
    @memcpy(out[pos..][0..hmac_size], &tag);
    pos += hmac_size;
    std.mem.writeInt(u32, out[pos..][0..4], @intCast(receiver_keys.len), .big);
    pos += 4;
    for (receiver_keys) |rk| {
        std.mem.writeInt(u32, out[pos..][0..4], rk.key_id, .big);
        pos += 4;
        const rmac = gmac(rk.key.slice(), iv, &tag);
        @memcpy(out[pos..][0..hmac_size], &rmac);
        pos += hmac_size;
    }
    std.debug.assert(pos == out.len);
    return out;
}

pub const DecodedSubmessage = struct {
    /// Complete plain submessage, header included; owned by the caller.
    plaintext: []u8,
    common_mac: [hmac_size]u8,
    receiver_mac_count: u32,
};

/// Verify and decrypt a protected submessage. When `receiver_key` is given,
/// a matching receiver-specific MAC must be present and valid (origin
/// authentication); otherwise receiver MACs are ignored, as Cyclone does.
pub fn decodeSubmessage(
    ctx: *const ProtectionContext,
    gpa: std.mem.Allocator,
    encoded: []const u8,
    receiver_key: ?ReceiverKey,
) !DecodedSubmessage {
    const prefix_hdr = try parseSubmessageHeader(encoded, ctx.prefix_smid);
    if (prefix_hdr.length < crypto_header_size) return error.InvalidCryptoHeader;
    const prefix_bytes = encoded[4..][0..crypto_header_size];
    const header = try CryptoHeader.decode(prefix_bytes);
    if (header.transform_kind != ctx.kind) return error.InvalidCryptoHeader;

    var pos: usize = 4 + prefix_hdr.length;
    if (pos > encoded.len) return error.Truncated;

    const body_hdr = try parseSubmessageHeader(encoded[pos..], null);
    var body: []const u8 = undefined;
    if (body_hdr.id == smid_sec_body) {
        if (body_hdr.length < 4) return error.InvalidCryptoHeader;
        const inner = std.mem.readInt(u32, encoded[pos + 4 ..][0..4], .big);
        if (inner > body_hdr.length - 4) return error.InvalidCryptoHeader;
        body = encoded[pos + 8 ..][0..inner];
        pos += 4 + body_hdr.length;
    } else {
        body = encoded[pos..][0 .. 4 + body_hdr.length];
        pos += 4 + body_hdr.length;
    }

    const postfix_hdr = try parseSubmessageHeader(encoded[pos..], ctx.postfix_smid);
    if (postfix_hdr.length < crypto_footer_min_size) return error.InvalidCryptoHeader;
    const footer = encoded[pos + 4 ..][0..postfix_hdr.length];
    var common_mac: [hmac_size]u8 = undefined;
    @memcpy(&common_mac, footer[0..hmac_size]);
    const count = std.mem.readInt(u32, footer[hmac_size..][0..4], .big);
    if (count > (postfix_hdr.length - crypto_footer_min_size) / receiver_mac_size)
        return error.InvalidCryptoHeader;
    const macs = footer[crypto_footer_min_size..][0 .. @as(usize, count) * receiver_mac_size];

    if (receiver_key) |rk| {
        var found = false;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const entry = macs[i * receiver_mac_size ..][0..receiver_mac_size];
            const key_id = std.mem.readInt(u32, entry[0..4], .big);
            if (key_id != rk.key_id) continue;
            var expected: [hmac_size]u8 = undefined;
            @memcpy(&expected, entry[4..][0..hmac_size]);
            const actual = gmac(rk.key.slice(), header.iv, &common_mac);
            if (!std.crypto.timing_safe.eql([hmac_size]u8, expected, actual))
                return error.AuthenticationFailed;
            found = true;
            break;
        }
        if (!found) return error.AuthenticationFailed;
    }

    const out = try gpa.alloc(u8, body.len);
    errdefer gpa.free(out);
    if (ctx.kind.encrypts()) {
        if (body_hdr.id != smid_sec_body) return error.InvalidCryptoHeader;
        try ctx.gcm.decrypt(header.iv, body, common_mac, out);
    } else {
        if (body_hdr.id == smid_sec_body) return error.InvalidCryptoHeader;
        const expected = ctx.gcm.gmac(header.iv, body);
        if (!std.crypto.timing_safe.eql([hmac_size]u8, expected, common_mac))
            return error.AuthenticationFailed;
        @memcpy(out, body);
    }
    return .{ .plaintext = out, .common_mac = common_mac, .receiver_mac_count = count };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn keyFromBytes(comptime bytes: []const u8) SessionKey {
    var key: SessionKey = .{ .len = bytes.len };
    @memcpy(key.bytes[0..bytes.len], bytes);
    return key;
}

fn masterKey() [master_key_size]u8 {
    var k: [master_key_size]u8 = undefined;
    for (&k, 0..) |*b, i| b.* = @intCast(i);
    return k;
}

fn masterSalt() [master_key_size]u8 {
    var s: [master_key_size]u8 = undefined;
    for (&s, 0..) |*b, i| b.* = @intCast(0x20 + i);
    return s;
}

fn oraclePlaintext() [32]u8 {
    var p: [32]u8 = undefined;
    for (&p, 0..) |*b, i| b.* = @intCast(0xa0 + i);
    return p;
}

// Vectors printed by the C oracle linked against
// /opt/ros/humble/lib/libdds_security_crypto.so (Cyclone DDS 0.10.5).
const oracle = struct {
    const session_key_128 = [16]u8{ 0x71, 0xd2, 0x31, 0xee, 0x91, 0xb6, 0x91, 0x42, 0x42, 0xbc, 0x3a, 0x5c, 0x7b, 0xdb, 0x10, 0x88 };
    const receiver_key_128 = [16]u8{ 0xa7, 0x12, 0x15, 0xb6, 0xcc, 0x56, 0xe2, 0x43, 0xec, 0x19, 0xf0, 0x08, 0xd1, 0x9d, 0x2f, 0xc6 };
    const session_key_256 = [32]u8{ 0x08, 0xb9, 0x95, 0xba, 0x77, 0x90, 0x61, 0xcb, 0xf9, 0x82, 0x06, 0xc6, 0x5e, 0x9b, 0x91, 0xda, 0xac, 0x0c, 0x17, 0x03, 0x34, 0xba, 0x72, 0x93, 0xba, 0x97, 0x12, 0x81, 0x98, 0xbf, 0xa1, 0xc4 };
    const receiver_key_256 = [32]u8{ 0xed, 0xe5, 0x35, 0x06, 0x61, 0x80, 0x14, 0xda, 0x18, 0x2b, 0xdb, 0x7a, 0x79, 0xb1, 0xbe, 0xcd, 0x94, 0x5c, 0x91, 0xdd, 0x5a, 0xb8, 0x82, 0xf4, 0xf3, 0xbc, 0x05, 0x7d, 0xa0, 0xbe, 0xdd, 0x62 };
    const gcm128_ct = [32]u8{ 0xa9, 0x22, 0xc7, 0x83, 0xf1, 0x6f, 0xbd, 0x8c, 0x31, 0xcb, 0xc9, 0xc0, 0x11, 0x11, 0x2d, 0x9b, 0x4a, 0x3f, 0x05, 0xb2, 0x6b, 0x52, 0xa2, 0x16, 0x46, 0x8b, 0x9d, 0x9c, 0xeb, 0x96, 0xef, 0x02 };
    const gcm128_tag = [16]u8{ 0x2d, 0x66, 0x75, 0x02, 0xbe, 0x05, 0x0a, 0xf7, 0x01, 0x38, 0x0d, 0x30, 0x57, 0x69, 0xec, 0xe0 };
    const gcm256_ct = [32]u8{ 0xbd, 0xd8, 0x09, 0x28, 0x20, 0x0a, 0x5e, 0xf0, 0xca, 0xcb, 0xe9, 0x55, 0x17, 0x2e, 0x6c, 0xa4, 0x68, 0x78, 0xdd, 0x6b, 0xdc, 0xb1, 0xbe, 0x96, 0x42, 0x79, 0xdb, 0x58, 0x94, 0x61, 0x41, 0x94 };
    const gcm256_tag = [16]u8{ 0x20, 0x79, 0xbe, 0x4c, 0xe9, 0xee, 0x56, 0x91, 0xeb, 0x3a, 0x5e, 0xbd, 0x45, 0x20, 0xe1, 0x22 };
    const gmac128_tag = [16]u8{ 0x0e, 0xfe, 0xa8, 0x71, 0x5f, 0x0d, 0xde, 0x56, 0xc1, 0xd2, 0x3f, 0xbf, 0x7a, 0x70, 0xa5, 0x94 };
    const gmac256_tag = [16]u8{ 0x82, 0xa1, 0x71, 0xf7, 0x9d, 0x75, 0x50, 0x1e, 0x75, 0x82, 0x3e, 0xe4, 0x77, 0x2a, 0x24, 0x32 };
    const receiver_mac128 = [16]u8{ 0xdb, 0x60, 0x97, 0xdd, 0x80, 0xf9, 0x07, 0x8a, 0xcd, 0xbf, 0xe0, 0x50, 0x46, 0x0e, 0xbb, 0xc6 };
};

const oracle_session_id: u32 = 0x11223344;
const oracle_suffix: u64 = 0x0102030405060708;

test "security: session key derivation matches Cyclone plugin" {
    const mk = masterKey();
    const ms = masterSalt();

    const k128 = deriveSessionKey(&mk, &ms, oracle_session_id, .aes128_gcm);
    try testing.expectEqualSlices(u8, &oracle.session_key_128, k128.slice());

    const k256 = deriveSessionKey(&mk, &ms, oracle_session_id, .aes256_gcm);
    try testing.expectEqualSlices(u8, &oracle.session_key_256, k256.slice());

    // GMAC kinds derive the same way as their GCM counterparts.
    const k128gmac = deriveSessionKey(&mk, &ms, oracle_session_id, .aes128_gmac);
    try testing.expect(k128.eql(&k128gmac));
}

test "security: receiver-specific key derivation matches Cyclone plugin" {
    const mk = masterKey();
    const ms = masterSalt();

    const r128 = deriveReceiverKey(&mk, &ms, oracle_session_id, .aes128_gcm);
    try testing.expectEqualSlices(u8, &oracle.receiver_key_128, r128.slice());

    const r256 = deriveReceiverKey(&mk, &ms, oracle_session_id, .aes256_gcm);
    try testing.expectEqualSlices(u8, &oracle.receiver_key_256, r256.slice());
}

test "security: IV layout is BE32 session id || BE64 suffix" {
    const iv = makeIv(oracle_session_id, oracle_suffix);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x11, 0x22, 0x33, 0x44, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 }, &iv);
    try testing.expectEqual(oracle_session_id, ivSessionId(&iv));
    try testing.expectEqual(oracle_suffix, ivSuffix(&iv));
}

test "security: AES-128-GCM encryption matches Cyclone plugin" {
    const iv = makeIv(oracle_session_id, oracle_suffix);
    const pt = oraclePlaintext();
    var ct: [32]u8 = undefined;
    var tag: [hmac_size]u8 = undefined;
    encrypt(&oracle.session_key_128, iv, &pt, &ct, &tag);
    try testing.expectEqualSlices(u8, &oracle.gcm128_ct, &ct);
    try testing.expectEqualSlices(u8, &oracle.gcm128_tag, &tag);

    var back: [32]u8 = undefined;
    try decrypt(&oracle.session_key_128, iv, &ct, tag, &back);
    try testing.expectEqualSlices(u8, &pt, &back);
}

test "security: AES-256-GCM encryption matches Cyclone plugin" {
    const iv = makeIv(oracle_session_id, oracle_suffix);
    const pt = oraclePlaintext();
    var ct: [32]u8 = undefined;
    var tag: [hmac_size]u8 = undefined;
    encrypt(&oracle.session_key_256, iv, &pt, &ct, &tag);
    try testing.expectEqualSlices(u8, &oracle.gcm256_ct, &ct);
    try testing.expectEqualSlices(u8, &oracle.gcm256_tag, &tag);

    var back: [32]u8 = undefined;
    try decrypt(&oracle.session_key_256, iv, &ct, tag, &back);
    try testing.expectEqualSlices(u8, &pt, &back);
}

test "security: GMAC matches Cyclone plugin" {
    const iv = makeIv(oracle_session_id, oracle_suffix);
    const pt = oraclePlaintext();
    try testing.expectEqualSlices(u8, &oracle.gmac128_tag, &gmac(&oracle.session_key_128, iv, &pt));
    try testing.expectEqualSlices(u8, &oracle.gmac256_tag, &gmac(&oracle.session_key_256, iv, &pt));

    // Receiver-specific MAC = GMAC over the common MAC.
    var common: [16]u8 = undefined;
    for (&common, 0..) |*b, i| b.* = @intCast(0x30 + i);
    const rmac = gmac(&oracle.receiver_key_128, iv, &common);
    try testing.expectEqualSlices(u8, &oracle.receiver_mac128, &rmac);
}

test "security: GCM decryption rejects tampered ciphertext and tag" {
    const iv = makeIv(oracle_session_id, oracle_suffix);
    const pt = oraclePlaintext();
    var ct: [32]u8 = undefined;
    var tag: [hmac_size]u8 = undefined;
    encrypt(&oracle.session_key_128, iv, &pt, &ct, &tag);

    var back: [32]u8 = undefined;
    var bad_ct = ct;
    bad_ct[0] ^= 0x01;
    try testing.expectError(error.AuthenticationFailed, decrypt(&oracle.session_key_128, iv, &bad_ct, tag, &back));

    var bad_tag = tag;
    bad_tag[15] ^= 0x80;
    try testing.expectError(error.AuthenticationFailed, decrypt(&oracle.session_key_128, iv, &ct, bad_tag, &back));
}

test "security: CryptoHeader encoding is big-endian transform identifier + IV" {
    const iv = makeIv(oracle_session_id, oracle_suffix);
    const header = CryptoHeader{ .transform_kind = .aes128_gcm, .transform_id = 0x55667788, .iv = iv };
    var bytes: [crypto_header_size]u8 = undefined;
    header.encode(&bytes);
    try testing.expectEqualSlices(u8, &[_]u8{
        0x00, 0x00, 0x00, 0x02, // AES128-GCM
        0x55, 0x66, 0x77, 0x88, // transform id
        0x11, 0x22, 0x33, 0x44,
        0x01, 0x02, 0x03, 0x04,
        0x05, 0x06, 0x07, 0x08,
    }, &bytes);

    const decoded = try CryptoHeader.decode(&bytes);
    try testing.expectEqual(TransformKind.aes128_gcm, decoded.transform_kind);
    try testing.expectEqual(@as(u32, 0x55667788), decoded.transform_id);
    try testing.expectEqual(oracle_session_id, decoded.sessionId());
}

test "security: protected payload layout matches encode_serialized_payload" {
    const mk = masterKey();
    const ms = masterSalt();
    var ctx = ProtectionContext.init(.aes128_gcm, 0x55667788, oracle_session_id, deriveSessionKey(&mk, &ms, oracle_session_id, .aes128_gcm));
    ctx.iv_suffix = oracle_suffix - 1;
    defer ctx.deinit();
    const pt = oraclePlaintext();
    const encoded = try encodePayload(&ctx, testing.allocator, &pt);
    defer testing.allocator.free(encoded);

    try testing.expectEqual(payloadLen(pt.len, .aes128_gcm), encoded.len);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x00, 0x02, 0x55, 0x66, 0x77, 0x88 }, encoded[0..8]);
    try testing.expectEqualSlices(u8, &makeIv(oracle_session_id, oracle_suffix), encoded[8..20]);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x00, 0x20 }, encoded[20..24]);
    try testing.expectEqualSlices(u8, &oracle.gcm128_ct, encoded[24..56]);
    try testing.expectEqualSlices(u8, &oracle.gcm128_tag, encoded[56..72]);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, encoded[72..76]);

    const parsed = try parsePayload(encoded);
    try testing.expectEqual(@as(u32, 0), parsed.receiver_mac_count);
    try testing.expectEqualSlices(u8, &oracle.gcm128_ct, parsed.body);

    var ctx_rx = ProtectionContext.init(.aes128_gcm, 0x55667788, oracle_session_id, deriveSessionKey(&mk, &ms, oracle_session_id, .aes128_gcm));
    defer ctx_rx.deinit();
    const decoded = try decodePayload(&ctx_rx, testing.allocator, encoded);
    defer testing.allocator.free(decoded);
    try testing.expectEqualSlices(u8, &pt, decoded);
}

test "security: sign-only payload layout embeds plaintext and GMAC" {
    const mk = masterKey();
    const ms = masterSalt();
    var ctx = ProtectionContext.init(.aes128_gmac, 0x55667788, oracle_session_id, deriveSessionKey(&mk, &ms, oracle_session_id, .aes128_gmac));
    ctx.iv_suffix = oracle_suffix - 1;
    defer ctx.deinit();
    const pt = oraclePlaintext();
    const encoded = try encodePayload(&ctx, testing.allocator, &pt);
    defer testing.allocator.free(encoded);

    // No length field in sign-only mode: plaintext directly after the header.
    try testing.expectEqual(crypto_header_size + pt.len + crypto_footer_min_size, encoded.len);
    try testing.expectEqualSlices(u8, &pt, encoded[crypto_header_size..][0..pt.len]);
    try testing.expectEqualSlices(u8, &oracle.gmac128_tag, encoded[crypto_header_size + pt.len ..][0..hmac_size]);

    var ctx_rx = ProtectionContext.init(.aes128_gmac, 0x55667788, oracle_session_id, deriveSessionKey(&mk, &ms, oracle_session_id, .aes128_gmac));
    defer ctx_rx.deinit();
    const decoded = try decodePayload(&ctx_rx, testing.allocator, encoded);
    defer testing.allocator.free(decoded);
    try testing.expectEqualSlices(u8, &pt, decoded);

    // Tampered signature must fail.
    const tampered = try testing.allocator.dupe(u8, encoded);
    defer testing.allocator.free(tampered);
    tampered[crypto_header_size] ^= 0x01;
    try testing.expectError(error.AuthenticationFailed, decodePayload(&ctx_rx, testing.allocator, tampered));
}

test "security: submessage protection round trip" {
    const mk = masterKey();
    const ms = masterSalt();
    const receiver_key = deriveReceiverKey(&mk, &ms, oracle_session_id, .aes128_gcm);

    var ctx = ProtectionContext.init(.aes128_gcm, 0x55667788, oracle_session_id, deriveSessionKey(&mk, &ms, oracle_session_id, .aes128_gcm));
    ctx.iv_suffix = oracle_suffix - 1;
    defer ctx.deinit();
    const plain_submsg = [_]u8{ 0x15, 0x05, 0x08, 0x00, 1, 2, 3, 4, 5, 6, 7, 8 };
    const encoded = try encodeSubmessage(&ctx, testing.allocator, &plain_submsg, &.{
        .{ .key_id = 0x0a0b0c0d, .key = receiver_key },
    });
    defer testing.allocator.free(encoded);

    // SEC_PREFIX submessage: id 0x31, endianness flag, 20 payload bytes.
    try testing.expectEqual(smid_sec_prefix, encoded[0]);
    try testing.expectEqual(@as(u8, smflag_endianness), encoded[1]);
    try testing.expectEqualSlices(u8, &[_]u8{ 20, 0 }, encoded[2..4]);
    try testing.expectEqualSlices(u8, &makeIv(oracle_session_id, oracle_suffix), encoded[12..24]);

    // SEC_BODY submessage: id 0x30, 4-byte length prefix + ciphertext.
    const body_off = 24;
    try testing.expectEqual(smid_sec_body, encoded[body_off]);
    try testing.expectEqualSlices(u8, &[_]u8{ 16, 0 }, encoded[body_off + 2 ..][0..2]);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 12 }, encoded[body_off + 4 ..][0..4]);

    // SEC_POSTFIX with one receiver-specific MAC.
    const footer_off = body_off + 8 + plain_submsg.len;
    try testing.expectEqual(smid_sec_postfix, encoded[footer_off]);
    try testing.expectEqualSlices(u8, &[_]u8{ 40, 0 }, encoded[footer_off + 2 ..][0..2]);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 1 }, encoded[footer_off + 20 ..][0..4]);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x0a, 0x0b, 0x0c, 0x0d }, encoded[footer_off + 24 ..][0..4]);

    var ctx_rx = ProtectionContext.init(.aes128_gcm, 0x55667788, oracle_session_id, deriveSessionKey(&mk, &ms, oracle_session_id, .aes128_gcm));
    defer ctx_rx.deinit();
    const decoded = try decodeSubmessage(&ctx_rx, testing.allocator, encoded, .{ .key_id = 0x0a0b0c0d, .key = receiver_key });
    defer testing.allocator.free(decoded.plaintext);
    try testing.expectEqualSlices(u8, &plain_submsg, decoded.plaintext);
    try testing.expectEqual(@as(u32, 1), decoded.receiver_mac_count);

    // Wrong receiver key id is rejected when origin authentication is required.
    const wrong_key = deriveReceiverKey(&mk, &ms, oracle_session_id + 1, .aes128_gcm);
    try testing.expectError(error.AuthenticationFailed, decodeSubmessage(&ctx_rx, testing.allocator, encoded, .{ .key_id = 0x0a0b0c0d, .key = wrong_key }));

    // Corrupted ciphertext fails the common MAC check.
    const tampered = try testing.allocator.dupe(u8, encoded);
    defer testing.allocator.free(tampered);
    tampered[body_off + 8] ^= 0x01;
    try testing.expectError(error.AuthenticationFailed, decodeSubmessage(&ctx_rx, testing.allocator, tampered, null));
}

test "security: sign-only submessage round trip" {
    const mk = masterKey();
    const ms = masterSalt();
    var ctx = ProtectionContext.init(.aes256_gmac, 7, oracle_session_id, deriveSessionKey(&mk, &ms, oracle_session_id, .aes256_gmac));
    defer ctx.deinit();
    const plain_submsg = [_]u8{ 0x07, 0x01, 0x08, 0x00, 0xde, 0xad, 0xbe, 0xef, 9, 8, 7, 6 };
    const encoded = try encodeSubmessage(&ctx, testing.allocator, &plain_submsg, &.{});
    defer testing.allocator.free(encoded);

    // No SEC_BODY in sign-only mode; the plain submessage sits between the
    // prefix and postfix submessages, header included.
    try testing.expectEqual(smid_sec_prefix, encoded[0]);
    try testing.expectEqualSlices(u8, &plain_submsg, encoded[24..][0..plain_submsg.len]);

    var ctx_rx = ProtectionContext.init(.aes256_gmac, 7, oracle_session_id, deriveSessionKey(&mk, &ms, oracle_session_id, .aes256_gmac));
    defer ctx_rx.deinit();
    const decoded = try decodeSubmessage(&ctx_rx, testing.allocator, encoded, null);
    defer testing.allocator.free(decoded.plaintext);
    try testing.expectEqualSlices(u8, &plain_submsg, decoded.plaintext);
}

test "security: malformed payloads are rejected" {
    try testing.expectError(error.Truncated, parsePayload(&[_]u8{0} ** 39));

    var bad_kind = [_]u8{0} ** (crypto_header_size + crypto_footer_min_size);
    bad_kind[3] = 9; // invalid transform kind
    try testing.expectError(error.InvalidCryptoHeader, parsePayload(&bad_kind));

    // Ciphertext length that exceeds the available bytes.
    var ctx = ProtectionContext.init(.aes128_gcm, 1, 1, keyFromBytes(&oracle.session_key_128));
    defer ctx.deinit();
    const encoded = try encodePayload(&ctx, testing.allocator, "abc");
    defer testing.allocator.free(encoded);
    try testing.expectError(error.Truncated, parsePayload(encoded[0 .. encoded.len - 1]));
    var too_long = try testing.allocator.dupe(u8, encoded);
    defer testing.allocator.free(too_long);
    std.mem.writeInt(u32, too_long[20..24], 0xffff, .big);
    try testing.expectError(error.Truncated, parsePayload(too_long));
}
