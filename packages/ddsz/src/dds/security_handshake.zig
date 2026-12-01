//! DDS-Security authentication handshake message contents.
//!
//! Builds and verifies the `HandshakeMessageToken` bodies exchanged by the
//! builtin PKI-DH authentication plugin (DDS-Security 1.1 §9.5.2.3):
//!
//!  * request token: c.id, c.perm, c.pdata, c.dsign_algo, c.kagree_algo,
//!    hash_c1, dh1, challenge1
//!  * reply token: the same five identity properties, dh2, challenge1,
//!    challenge2, dh1, hash_c2, hash_c1, signature
//!  * final token: challenge1, challenge2, dh1, dh2, hash_c2, hash_c1,
//!    signature
//!
//! hashes and signatures are computed over the CDR (big-endian) serialization
//! of a `BinaryPropertyArray`, exactly as CycloneDDS does. RSA-PSS/SHA-256
//! signature verification uses vail; the certificate/key-agreement layers
//! (X.509, ECDH) build on top of this module.

const std = @import("std");
const vail = @import("vail");
const exchange = @import("security_exchange.zig");

pub const challenge_size = 32;
pub const hash_size = 32;

pub const prop_c_id = "c.id";
pub const prop_c_perm = "c.perm";
pub const prop_c_pdata = "c.pdata";
pub const prop_c_dsign_algo = "c.dsign_algo";
pub const prop_c_kagree_algo = "c.kagree_algo";
pub const prop_hash_c1 = "hash_c1";
pub const prop_hash_c2 = "hash_c2";
pub const prop_dh1 = "dh1";
pub const prop_dh2 = "dh2";
pub const prop_challenge1 = "challenge1";
pub const prop_challenge2 = "challenge2";
pub const prop_signature = "signature";
pub const prop_future_challenge = "future_challenge";

pub const dsign_rsa_pss_sha256 = "RSASSA-PSS-SHA256";
pub const dsign_ecdsa_sha256 = "ECDSA-SHA256";
pub const kagree_dh_modp2048 = "DH+MODP-2048-256";
pub const kagree_ecdh_prime256v1 = "ECDH+prime256v1-CEUM";

/// CycloneDDS stores string binary-property values with their trailing NUL
/// included in the octet sequence; strip it before comparing.
pub fn propertyString(value: []const u8) []const u8 {
    if (value.len != 0 and value[value.len - 1] == 0) return value[0 .. value.len - 1];
    return value;
}

pub const Error = exchange.Error || error{
    InvalidChallenge,
    InvalidHash,
    MissingProperty,
    UnsupportedSignatureAlgorithm,
    InvalidSignature,
} || std.mem.Allocator.Error;

/// SHA-256 over the CDR serialization of a binary property array. This is
/// the `hash_c1`/`hash_c2` computation of the builtin authentication plugin.
pub fn hashProperties(
    gpa: std.mem.Allocator,
    properties: []const exchange.BinaryProperty,
) Error![hash_size]u8 {
    const encoded = try exchange.encodeBinaryPropertyArray(gpa, properties, .big);
    defer gpa.free(encoded);
    var hash: [hash_size]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(encoded, &hash, .{});
    return hash;
}

fn baseProperties(params: anytype) [5]exchange.BinaryProperty {
    return .{
        .{ .name = prop_c_id, .value = params.certificate },
        .{ .name = prop_c_perm, .value = params.permissions },
        .{ .name = prop_c_pdata, .value = params.participant_data },
        .{ .name = prop_c_dsign_algo, .value = params.dsign_algo },
        .{ .name = prop_c_kagree_algo, .value = params.kagree_algo },
    };
}

pub const RequestParams = struct {
    certificate: []const u8,
    permissions: []const u8 = "",
    participant_data: []const u8,
    dsign_algo: []const u8,
    kagree_algo: []const u8,
    dh_public_key: []const u8,
    challenge1: []const u8,
    include_hash_c1: bool = true,
};

/// Build a `DDS:Auth:PKI-DH:1.0+Req` token. All returned slices live in
/// `arena` or reference the caller-provided parameter slices.
pub fn buildRequestToken(
    arena: std.mem.Allocator,
    params: RequestParams,
) Error!exchange.DataHolder {
    if (params.challenge1.len != challenge_size) return error.InvalidChallenge;
    const base = baseProperties(params);
    const hash = try hashProperties(arena, &base);

    var properties: std.ArrayListUnmanaged(exchange.BinaryProperty) = .empty;
    try properties.appendSlice(arena, &base);
    if (params.include_hash_c1) {
        const hash_copy = try arena.dupe(u8, &hash);
        try properties.append(arena, .{ .name = prop_hash_c1, .value = hash_copy });
    }
    try properties.append(arena, .{ .name = prop_dh1, .value = params.dh_public_key });
    try properties.append(arena, .{ .name = prop_challenge1, .value = params.challenge1 });

    return .{
        .class_id = exchange.handshake_request_token_class_id,
        .binary_properties = try properties.toOwnedSlice(arena),
    };
}

pub const ReplyParams = struct {
    certificate: []const u8,
    permissions: []const u8 = "",
    participant_data: []const u8,
    dsign_algo: []const u8,
    kagree_algo: []const u8,
    /// Initiator's challenge and DH public key from the request token.
    challenge1: []const u8,
    dh1: []const u8,
    hash_c1: []const u8,
    /// Replier's own challenge and DH public key.
    challenge2: []const u8,
    dh2: []const u8,
    signature: []const u8,
};

/// Build a `DDS:Auth:PKI-DH:1.0+Reply` token. The signature must cover
/// `replySignaturePayload` for the same fields.
pub fn buildReplyToken(
    arena: std.mem.Allocator,
    params: ReplyParams,
) Error!exchange.DataHolder {
    if (params.challenge1.len != challenge_size or params.challenge2.len != challenge_size)
        return error.InvalidChallenge;
    if (params.hash_c1.len != hash_size) return error.InvalidHash;
    const base = baseProperties(params);
    const hash_c2 = try hashProperties(arena, &base);
    const hash_c2_copy = try arena.dupe(u8, &hash_c2);

    var properties: std.ArrayListUnmanaged(exchange.BinaryProperty) = .empty;
    try properties.appendSlice(arena, &base);
    try properties.append(arena, .{ .name = prop_dh2, .value = params.dh2 });
    try properties.append(arena, .{ .name = prop_challenge1, .value = params.challenge1 });
    try properties.append(arena, .{ .name = prop_challenge2, .value = params.challenge2 });
    try properties.append(arena, .{ .name = prop_dh1, .value = params.dh1 });
    try properties.append(arena, .{ .name = prop_hash_c2, .value = hash_c2_copy });
    try properties.append(arena, .{ .name = prop_hash_c1, .value = params.hash_c1 });
    try properties.append(arena, .{ .name = prop_signature, .value = params.signature });

    return .{
        .class_id = exchange.handshake_reply_token_class_id,
        .binary_properties = try properties.toOwnedSlice(arena),
    };
}

pub const SignatureFields = struct {
    hash_c1: []const u8,
    challenge1: []const u8,
    dh1: []const u8,
    hash_c2: []const u8,
    challenge2: []const u8,
    dh2: []const u8,
};

/// Signature input for the reply message: hash_c2, challenge2, dh2,
/// challenge1, dh1, hash_c1.
pub fn replySignaturePayload(
    arena: std.mem.Allocator,
    fields: SignatureFields,
) Error![]u8 {
    if (fields.hash_c1.len != hash_size or fields.hash_c2.len != hash_size)
        return error.InvalidHash;
    if (fields.challenge1.len != challenge_size or fields.challenge2.len != challenge_size)
        return error.InvalidChallenge;
    const properties = [_]exchange.BinaryProperty{
        .{ .name = prop_hash_c2, .value = fields.hash_c2 },
        .{ .name = prop_challenge2, .value = fields.challenge2 },
        .{ .name = prop_dh2, .value = fields.dh2 },
        .{ .name = prop_challenge1, .value = fields.challenge1 },
        .{ .name = prop_dh1, .value = fields.dh1 },
        .{ .name = prop_hash_c1, .value = fields.hash_c1 },
    };
    return exchange.encodeBinaryPropertyArray(arena, &properties, .big);
}

/// Signature input for the final message: hash_c1, challenge1, dh1,
/// challenge2, dh2, hash_c2.
pub fn finalSignaturePayload(
    arena: std.mem.Allocator,
    fields: SignatureFields,
) Error![]u8 {
    if (fields.hash_c1.len != hash_size or fields.hash_c2.len != hash_size)
        return error.InvalidHash;
    if (fields.challenge1.len != challenge_size or fields.challenge2.len != challenge_size)
        return error.InvalidChallenge;
    const properties = [_]exchange.BinaryProperty{
        .{ .name = prop_hash_c1, .value = fields.hash_c1 },
        .{ .name = prop_challenge1, .value = fields.challenge1 },
        .{ .name = prop_dh1, .value = fields.dh1 },
        .{ .name = prop_challenge2, .value = fields.challenge2 },
        .{ .name = prop_dh2, .value = fields.dh2 },
        .{ .name = prop_hash_c2, .value = fields.hash_c2 },
    };
    return exchange.encodeBinaryPropertyArray(arena, &properties, .big);
}

pub const FinalParams = struct {
    hash_c1: []const u8,
    challenge1: []const u8,
    dh1: []const u8,
    hash_c2: []const u8,
    challenge2: []const u8,
    dh2: []const u8,
    signature: []const u8,
};

/// Build a `DDS:Auth:PKI-DH:1.0+Final` token.
pub fn buildFinalToken(
    arena: std.mem.Allocator,
    params: FinalParams,
) Error!exchange.DataHolder {
    if (params.hash_c1.len != hash_size or params.hash_c2.len != hash_size)
        return error.InvalidHash;
    if (params.challenge1.len != challenge_size or params.challenge2.len != challenge_size)
        return error.InvalidChallenge;

    var properties: std.ArrayListUnmanaged(exchange.BinaryProperty) = .empty;
    try properties.append(arena, .{ .name = prop_challenge1, .value = params.challenge1 });
    try properties.append(arena, .{ .name = prop_challenge2, .value = params.challenge2 });
    try properties.append(arena, .{ .name = prop_dh1, .value = params.dh1 });
    try properties.append(arena, .{ .name = prop_dh2, .value = params.dh2 });
    try properties.append(arena, .{ .name = prop_hash_c2, .value = params.hash_c2 });
    try properties.append(arena, .{ .name = prop_hash_c1, .value = params.hash_c1 });
    try properties.append(arena, .{ .name = prop_signature, .value = params.signature });

    return .{
        .class_id = exchange.handshake_final_token_class_id,
        .binary_properties = try properties.toOwnedSlice(arena),
    };
}

fn stripLeadingZeros(bytes: []const u8) []const u8 {
    var i: usize = 0;
    while (i + 1 < bytes.len and bytes[i] == 0) : (i += 1) {}
    return bytes[i..];
}

fn mgf1XorSha256(db: []u8, seed: []const u8) void {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var counter: u32 = 0;
    var offset: usize = 0;
    var block: [Sha256.digest_length]u8 = undefined;
    while (offset < db.len) : (counter += 1) {
        var hasher = Sha256.init(.{});
        hasher.update(seed);
        var encoded: [4]u8 = undefined;
        std.mem.writeInt(u32, &encoded, counter, .big);
        hasher.update(&encoded);
        hasher.final(&block);
        const count = @min(block.len, db.len - offset);
        for (db[offset..][0..count], block[0..count]) |*byte, mask| byte.* ^= mask;
        offset += count;
    }
}

fn emsaPssVerifySha256(message: []const u8, em: []u8, em_bits: usize) Error!void {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const h_len = Sha256.digest_length;
    const em_len = em.len;
    if (em_len < h_len + 2 or em[em_len - 1] != 0xbc) return error.InvalidSignature;
    if (em_bits == 0 or em_bits > em_len * 8) return error.InvalidSignature;
    const db_len = em_len - h_len - 1;
    const h = em[db_len..][0..h_len];
    const unused_bits = em_len * 8 - em_bits;
    if (unused_bits >= 8) return error.InvalidSignature;
    if (unused_bits != 0 and (em[0] >> @intCast(8 - unused_bits)) != 0)
        return error.InvalidSignature;

    mgf1XorSha256(em[0..db_len], h);
    em[0] &= @as(u8, 0xff) >> @intCast(unused_bits);

    var separator: usize = 0;
    while (separator < db_len and em[separator] == 0) : (separator += 1) {}
    if (separator == db_len or em[separator] != 1) return error.InvalidSignature;
    const salt = em[separator + 1 .. db_len];

    var message_hash: [h_len]u8 = undefined;
    Sha256.hash(message, &message_hash, .{});
    var hasher = Sha256.init(.{});
    const zeros = [_]u8{0} ** 8;
    hasher.update(&zeros);
    hasher.update(&message_hash);
    hasher.update(salt);
    var expected: [h_len]u8 = undefined;
    hasher.final(&expected);
    if (!std.crypto.timing_safe.eql([h_len]u8, h.*, expected)) return error.InvalidSignature;
}

/// Verify an RSASSA-PSS/SHA-256 signature with automatic salt length.
///
/// CycloneDDS uses OpenSSL's default PSS signing salt length (maximum
/// permissible, 222 bytes for RSA-2048), so vail's auto-salt verifier is used
/// for the RSA-2048/65537 identities that DDS-Security deployments carry.
/// Other key sizes fall back to a generic RSAVP1 + EMSA-PSS verification that
/// accepts any valid salt length.
pub fn verifyRsaPssSha256(
    modulus: []const u8,
    exponent: []const u8,
    message: []const u8,
    signature: []const u8,
) Error!void {
    const normalized_modulus = stripLeadingZeros(modulus);
    const normalized_exponent = stripLeadingZeros(exponent);
    if (normalized_modulus.len == 256 and std.mem.eql(u8, normalized_exponent, "\x01\x00\x01")) {
        var public_key = vail.crypto.rsa.PreparedPublicKey.init(
            normalized_exponent,
            normalized_modulus,
        ) catch return error.InvalidSignature;
        public_key.verifyPssSha256AutoSalt(&.{message}, signature) catch
            return error.InvalidSignature;
        return;
    }
    try verifyRsaPssSha256Generic(normalized_modulus, normalized_exponent, message, signature);
}

fn verifyRsaPssSha256Generic(
    modulus: []const u8,
    exponent: []const u8,
    message: []const u8,
    signature: []const u8,
) Error!void {
    const max_bits = 4096;
    const Modulus = std.crypto.ff.Modulus(max_bits);
    const Fe = Modulus.Fe;

    const m = Modulus.fromBytes(modulus, .big) catch return error.InvalidSignature;
    if (signature.len > modulus.len) return error.InvalidSignature;
    const s = Fe.fromBytes(m, signature, .big) catch return error.InvalidSignature;
    const e = Fe.fromBytes(m, exponent, .big) catch return error.InvalidSignature;
    const em_fe = m.powPublic(s, e) catch return error.InvalidSignature;

    const em_bits = m.bits() - 1;
    const em_len = (em_bits + 7) / 8;
    if (em_len > 512) return error.InvalidSignature;
    var em_buffer: [512]u8 = undefined;
    em_fe.toBytes(em_buffer[0..em_len], .big) catch return error.InvalidSignature;
    try emsaPssVerifySha256(message, em_buffer[0..em_len], em_bits);
}

/// Verify an ECDSA-with-SHA256 signature over `message` with a SEC1 P-256
/// public key. The signature is DER-encoded, as produced by OpenSSL.
pub fn verifyEcdsaSha256(
    sec1_public_key: []const u8,
    message: []const u8,
    signature_der: []const u8,
) Error!void {
    const Scheme = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const public_key = Scheme.PublicKey.fromSec1(sec1_public_key) catch return error.InvalidSignature;
    const signature = Scheme.Signature.fromDer(signature_der) catch return error.InvalidSignature;
    vail.crypto.p256.verify(std.crypto.hash.sha2.Sha256, message, signature, public_key) catch
        return error.InvalidSignature;
}

/// Extract the six properties covered by a reply/final signature.
pub fn tokenSignatureFields(token: exchange.DataHolder) Error!SignatureFields {
    return .{
        .hash_c1 = exchange.findBinaryProperty(token, prop_hash_c1) orelse return error.MissingProperty,
        .challenge1 = exchange.findBinaryProperty(token, prop_challenge1) orelse return error.MissingProperty,
        .dh1 = exchange.findBinaryProperty(token, prop_dh1) orelse return error.MissingProperty,
        .hash_c2 = exchange.findBinaryProperty(token, prop_hash_c2) orelse return error.MissingProperty,
        .challenge2 = exchange.findBinaryProperty(token, prop_challenge2) orelse return error.MissingProperty,
        .dh2 = exchange.findBinaryProperty(token, prop_dh2) orelse return error.MissingProperty,
    };
}

/// Verify the signature of a reply token and check that all signed
/// properties are present. Only RSASSA-PSS-SHA256 is supported so far.
pub fn verifyReplySignature(
    arena: std.mem.Allocator,
    modulus: []const u8,
    exponent: []const u8,
    token: exchange.DataHolder,
) Error!void {
    const algorithm = exchange.findBinaryProperty(token, prop_c_dsign_algo) orelse
        return error.MissingProperty;
    if (!std.mem.eql(u8, algorithm, dsign_rsa_pss_sha256))
        return error.UnsupportedSignatureAlgorithm;

    const fields = try tokenSignatureFields(token);
    const signature = exchange.findBinaryProperty(token, prop_signature) orelse
        return error.MissingProperty;

    const payload = try replySignaturePayload(arena, fields);
    defer arena.free(payload);
    try verifyRsaPssSha256(modulus, exponent, payload, signature);
}

/// Verify the signature of a final token (the negotiated signature algorithm
/// is known from the preceding handshake messages).
pub fn verifyFinalSignature(
    arena: std.mem.Allocator,
    modulus: []const u8,
    exponent: []const u8,
    token: exchange.DataHolder,
) Error!void {
    const fields = try tokenSignatureFields(token);
    const signature = exchange.findBinaryProperty(token, prop_signature) orelse
        return error.MissingProperty;

    const payload = try finalSignaturePayload(arena, fields);
    defer arena.free(payload);
    try verifyRsaPssSha256(modulus, exponent, payload, signature);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn hexBytes(comptime hex: []const u8) [(hex.len + 1) / 3]u8 {
    var out: [(hex.len + 1) / 3]u8 = undefined;
    for (&out, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, hex[i * 3 .. i * 3 + 2], 16) catch unreachable;
    }
    return out;
}

// Produced by CycloneDDS 0.10.5
// `DDS_Security_Serialize_BinaryPropertyArray` for the five identity
// properties used by hash_c1/hash_c2.
const oracle_base_props_hex =
    "00 00 00 05 00 00 00 05 63 2e 69 64 00 00 00 00 " ++
    "00 00 00 04 01 02 03 04 00 00 00 07 63 2e 70 65 " ++
    "72 6d 00 00 00 00 00 0b 70 65 72 6d 69 73 73 69 " ++
    "6f 6e 73 00 00 00 00 08 63 2e 70 64 61 74 61 00 " ++
    "00 00 00 02 aa bb 00 00 00 00 00 0d 63 2e 64 73 " ++
    "69 67 6e 5f 61 6c 67 6f 00 00 00 00 00 00 00 11 " ++
    "52 53 41 53 53 41 2d 50 53 53 2d 53 48 41 32 35 " ++
    "36 00 00 00 00 00 00 0e 63 2e 6b 61 67 72 65 65 " ++
    "5f 61 6c 67 6f 00 00 00 00 00 00 14 45 43 44 48 " ++
    "2b 70 72 69 6d 65 32 35 36 76 31 2d 43 45 55 4d ";

const oracle_hash_c1_hex =
    "83 7f c4 79 34 d5 bb 91 92 f9 12 0c 51 97 82 75 " ++
    "33 5d e0 6b 1b 50 10 eb fb d9 88 07 10 0e 62 b0 ";

// Produced by CycloneDDS 0.10.5 for the reply signature property order.
const oracle_reply_payload_hex =
    "00 00 00 06 00 00 00 08 68 61 73 68 5f 63 32 00 " ++
    "00 00 00 20 10 11 12 13 14 15 16 17 18 19 1a 1b " ++
    "1c 1d 1e 1f 20 21 22 23 24 25 26 27 28 29 2a 2b " ++
    "2c 2d 2e 2f 00 00 00 0b 63 68 61 6c 6c 65 6e 67 " ++
    "65 32 00 00 00 00 00 20 20 21 22 23 24 25 26 27 " ++
    "28 29 2a 2b 2c 2d 2e 2f 30 31 32 33 34 35 36 37 " ++
    "38 39 3a 3b 3c 3d 3e 3f 00 00 00 04 64 68 32 00 " ++
    "00 00 00 04 30 31 32 33 00 00 00 0b 63 68 61 6c " ++
    "6c 65 6e 67 65 31 00 00 00 00 00 20 40 41 42 43 " ++
    "44 45 46 47 48 49 4a 4b 4c 4d 4e 4f 50 51 52 53 " ++
    "54 55 56 57 58 59 5a 5b 5c 5d 5e 5f 00 00 00 04 " ++
    "64 68 31 00 00 00 00 04 50 51 52 53 00 00 00 08 " ++
    "68 61 73 68 5f 63 31 00 00 00 00 20 60 61 62 63 " ++
    "64 65 66 67 68 69 6a 6b 6c 6d 6e 6f 70 71 72 73 " ++
    "74 75 76 77 78 79 7a 7b 7c 7d 7e 7f ";

const test_private_key_der = @embedFile("testdata/rsa_2048_test.der");
const test_reply_signature = @embedFile("testdata/rsa_2048_reply.sig");
const test_reply_maxsalt_signature = @embedFile("testdata/rsa_2048_reply_maxsalt.sig");

fn testBaseParams() struct {
    certificate: [4]u8,
    permissions: []const u8,
    participant_data: [2]u8,
    dsign_algo: []const u8,
    kagree_algo: []const u8,
} {
    return .{
        .certificate = .{ 1, 2, 3, 4 },
        .permissions = "permissions",
        .participant_data = .{ 0xaa, 0xbb },
        .dsign_algo = dsign_rsa_pss_sha256,
        .kagree_algo = kagree_ecdh_prime256v1,
    };
}

fn sequenceBytes(comptime start: u8, comptime len: usize) [len]u8 {
    var out: [len]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = start +% @as(u8, @intCast(i));
    return out;
}

test "security handshake: propertyString strips a trailing NUL" {
    try testing.expectEqualStrings("RSASSA-PSS-SHA256", propertyString("RSASSA-PSS-SHA256\x00"));
    try testing.expectEqualStrings("RSASSA-PSS-SHA256", propertyString("RSASSA-PSS-SHA256"));
    try testing.expectEqualStrings("", propertyString(&[_]u8{0}));
}

test "security handshake: base property serialization matches CycloneDDS" {
    const base = testBaseParams();
    const properties = [_]exchange.BinaryProperty{
        .{ .name = prop_c_id, .value = &base.certificate },
        .{ .name = prop_c_perm, .value = base.permissions },
        .{ .name = prop_c_pdata, .value = &base.participant_data },
        .{ .name = prop_c_dsign_algo, .value = base.dsign_algo },
        .{ .name = prop_c_kagree_algo, .value = base.kagree_algo },
    };
    const expected = hexBytes(oracle_base_props_hex);
    const encoded = try exchange.encodeBinaryPropertyArray(testing.allocator, &properties, .big);
    defer testing.allocator.free(encoded);
    try testing.expectEqualSlices(u8, &expected, encoded);

    const hash = try hashProperties(testing.allocator, &properties);
    try testing.expectEqualSlices(u8, &hexBytes(oracle_hash_c1_hex), &hash);
}

test "security handshake: request token layout and hash_c1" {
    const base = testBaseParams();
    const challenge = sequenceBytes(0x70, challenge_size);
    const dh = [_]u8{ 0xde, 0xad, 0xbe, 0xef };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token = try buildRequestToken(arena, .{
        .certificate = &base.certificate,
        .permissions = base.permissions,
        .participant_data = &base.participant_data,
        .dsign_algo = base.dsign_algo,
        .kagree_algo = base.kagree_algo,
        .dh_public_key = &dh,
        .challenge1 = &challenge,
    });
    try testing.expectEqualStrings(exchange.handshake_request_token_class_id, token.class_id);
    try testing.expectEqual(@as(usize, 8), token.binary_properties.len);
    try testing.expectEqualStrings(prop_c_id, token.binary_properties[0].name);
    try testing.expectEqualStrings(prop_c_kagree_algo, token.binary_properties[4].name);
    try testing.expectEqualStrings(prop_hash_c1, token.binary_properties[5].name);
    try testing.expectEqualStrings(prop_dh1, token.binary_properties[6].name);
    try testing.expectEqualStrings(prop_challenge1, token.binary_properties[7].name);
    try testing.expectEqualSlices(u8, &hexBytes(oracle_hash_c1_hex), exchange.findBinaryProperty(token, prop_hash_c1).?);
    try testing.expectEqualSlices(u8, &challenge, exchange.findBinaryProperty(token, prop_challenge1).?);

    // Re-encoding the token with the security serializer is stable.
    const encoded = try exchange.encodeDataHolder(testing.allocator, token, .big);
    defer testing.allocator.free(encoded);
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const decoded = try exchange.decodeDataHolder(arena2.allocator(), encoded, .big);
    try testing.expectEqualStrings(exchange.handshake_request_token_class_id, decoded.class_id);
    try testing.expectEqualSlices(u8, &hexBytes(oracle_hash_c1_hex), exchange.findBinaryProperty(decoded, prop_hash_c1).?);
}

test "security handshake: reply signature payload matches CycloneDDS" {
    const fields = SignatureFields{
        .hash_c1 = &sequenceBytes(0x60, hash_size),
        .challenge1 = &sequenceBytes(0x40, challenge_size),
        .dh1 = &[_]u8{ 0x50, 0x51, 0x52, 0x53 },
        .hash_c2 = &sequenceBytes(0x10, hash_size),
        .challenge2 = &sequenceBytes(0x20, challenge_size),
        .dh2 = &[_]u8{ 0x30, 0x31, 0x32, 0x33 },
    };
    const payload = try replySignaturePayload(testing.allocator, fields);
    defer testing.allocator.free(payload);
    try testing.expectEqualSlices(u8, &hexBytes(oracle_reply_payload_hex), payload);
}

test "security handshake: OpenSSL RSA-PSS signature verifies" {
    const key = try vail.crypto.rsa.PrivateKey.fromDer(test_private_key_der);
    const payload = hexBytes(oracle_reply_payload_hex);
    try verifyRsaPssSha256(key.modulus, key.public_exponent, &payload, test_reply_signature);

    // CycloneDDS uses OpenSSL's default (maximum) PSS salt length.
    try verifyRsaPssSha256(key.modulus, key.public_exponent, &payload, test_reply_maxsalt_signature);
    // The generic non-2048-bit fallback must accept the same signatures.
    try verifyRsaPssSha256Generic(key.modulus, key.public_exponent, &payload, test_reply_signature);
    try verifyRsaPssSha256Generic(key.modulus, key.public_exponent, &payload, test_reply_maxsalt_signature);

    var tampered = payload;
    tampered[8] ^= 0x01;
    try testing.expectError(error.InvalidSignature, verifyRsaPssSha256(key.modulus, key.public_exponent, &tampered, test_reply_signature));

    var bad_signature: [256]u8 = undefined;
    @memcpy(&bad_signature, test_reply_signature);
    bad_signature[0] ^= 0x01;
    try testing.expectError(error.InvalidSignature, verifyRsaPssSha256(key.modulus, key.public_exponent, &payload, &bad_signature));
}

test "security handshake: reply token round trip and signature verification" {
    const key = try vail.crypto.rsa.PrivateKey.fromDer(test_private_key_der);
    const base = testBaseParams();
    const hash_c1 = sequenceBytes(0x60, hash_size);
    const challenge1 = sequenceBytes(0x40, challenge_size);
    const challenge2 = sequenceBytes(0x20, challenge_size);
    const dh1 = [_]u8{ 0x50, 0x51, 0x52, 0x53 };
    const dh2 = [_]u8{ 0x30, 0x31, 0x32, 0x33 };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // hash_c2 is derived from the same five identity properties, so it
    // equals the CycloneDDS hash_c1 vector.
    const hash_c2 = try hashProperties(arena, &[_]exchange.BinaryProperty{
        .{ .name = prop_c_id, .value = &base.certificate },
        .{ .name = prop_c_perm, .value = base.permissions },
        .{ .name = prop_c_pdata, .value = &base.participant_data },
        .{ .name = prop_c_dsign_algo, .value = base.dsign_algo },
        .{ .name = prop_c_kagree_algo, .value = base.kagree_algo },
    });
    try testing.expectEqualSlices(u8, &hexBytes(oracle_hash_c1_hex), &hash_c2);

    const payload = try replySignaturePayload(arena, .{
        .hash_c1 = &hash_c1,
        .challenge1 = &challenge1,
        .dh1 = &dh1,
        .hash_c2 = &hash_c2,
        .challenge2 = &challenge2,
        .dh2 = &dh2,
    });
    var signature: [256]u8 = undefined;
    const signature_len = try key.signPssSha256(payload, &sequenceBytes(0x5a, 32), &signature);

    const token = try buildReplyToken(arena, .{
        .certificate = &base.certificate,
        .permissions = base.permissions,
        .participant_data = &base.participant_data,
        .dsign_algo = base.dsign_algo,
        .kagree_algo = base.kagree_algo,
        .challenge1 = &challenge1,
        .dh1 = &dh1,
        .hash_c1 = &hash_c1,
        .challenge2 = &challenge2,
        .dh2 = &dh2,
        .signature = signature[0..signature_len],
    });
    try testing.expectEqualStrings(exchange.handshake_reply_token_class_id, token.class_id);
    try testing.expectEqual(@as(usize, 12), token.binary_properties.len);
    try testing.expectEqualStrings(prop_dh2, token.binary_properties[5].name);
    try testing.expectEqualStrings(prop_signature, token.binary_properties[11].name);

    // Encode/decode through the wire format, then verify the signature.
    const encoded = try exchange.encodeDataHolder(testing.allocator, token, .big);
    defer testing.allocator.free(encoded);
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const decoded = try exchange.decodeDataHolder(arena2.allocator(), encoded, .big);
    try verifyReplySignature(arena2.allocator(), key.modulus, key.public_exponent, decoded);

    // A tampered challenge invalidates the signature.
    const challenge_bytes = try arena2.allocator().dupe(u8, &challenge2);
    challenge_bytes[0] ^= 0x01;
    const bad_token = try buildReplyToken(arena2.allocator(), .{
        .certificate = &base.certificate,
        .permissions = base.permissions,
        .participant_data = &base.participant_data,
        .dsign_algo = base.dsign_algo,
        .kagree_algo = base.kagree_algo,
        .challenge1 = &challenge1,
        .dh1 = &dh1,
        .hash_c1 = &hash_c1,
        .challenge2 = challenge_bytes,
        .dh2 = &dh2,
        .signature = signature[0..signature_len],
    });
    try testing.expectError(error.InvalidSignature, verifyReplySignature(arena2.allocator(), key.modulus, key.public_exponent, bad_token));
}

test "security handshake: final token signature verification" {
    const key = try vail.crypto.rsa.PrivateKey.fromDer(test_private_key_der);
    const hash_c1 = sequenceBytes(0x60, hash_size);
    const hash_c2 = sequenceBytes(0x10, hash_size);
    const challenge1 = sequenceBytes(0x40, challenge_size);
    const challenge2 = sequenceBytes(0x20, challenge_size);
    const dh1 = [_]u8{ 0x50, 0x51, 0x52, 0x53 };
    const dh2 = [_]u8{ 0x30, 0x31, 0x32, 0x33 };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const payload = try finalSignaturePayload(arena, .{
        .hash_c1 = &hash_c1,
        .challenge1 = &challenge1,
        .dh1 = &dh1,
        .hash_c2 = &hash_c2,
        .challenge2 = &challenge2,
        .dh2 = &dh2,
    });
    var signature: [256]u8 = undefined;
    const signature_len = try key.signPssSha256(payload, &sequenceBytes(0x6b, 32), &signature);

    const token = try buildFinalToken(arena, .{
        .hash_c1 = &hash_c1,
        .challenge1 = &challenge1,
        .dh1 = &dh1,
        .hash_c2 = &hash_c2,
        .challenge2 = &challenge2,
        .dh2 = &dh2,
        .signature = signature[0..signature_len],
    });
    try testing.expectEqualStrings(exchange.handshake_final_token_class_id, token.class_id);
    try testing.expectEqual(@as(usize, 7), token.binary_properties.len);
    try testing.expectEqualStrings(prop_challenge1, token.binary_properties[0].name);
    try testing.expectEqualStrings(prop_hash_c1, token.binary_properties[5].name);
    try testing.expectEqualStrings(prop_signature, token.binary_properties[6].name);
    try verifyFinalSignature(arena, key.modulus, key.public_exponent, token);
}
