//! DDS-Security key-exchange material and crypto tokens.
//!
//! The authentication handshake yields a shared secret plus both challenges.
//! The cryptographic plugin derives the participant-to-participant key
//! exchange material from them (DDS-Security 1.1 tables 67/68, CycloneDDS
//! `calculate_kx_keys`):
//!
//!   master_salt       = HMAC-SHA256(SHA256(c1 || "keyexchange salt" || c2), secret)
//!   master_sender_key = HMAC-SHA256(SHA256(c2 || "key exchange key" || c1), secret)
//!
//! The material is exchanged in `DDS:Crypto:AES_GCM_GMAC` tokens whose
//! `dds.cryp.keymat` binary property carries a `KeyMaterial_AES_GCM_GMAC`
//! (CycloneDDS `DDS_CRYPTOTOKEN_PROP_KEYMAT`). The spec's `key_material`
//! spelling is accepted when parsing.

const std = @import("std");
const exchange = @import("security_exchange.zig");

pub const kx_salt_cookie = "keyexchange salt";
pub const kx_key_cookie = "key exchange key";
pub const crypto_token_class_id = "DDS:Crypto:AES_GCM_GMAC";
pub const key_material_property = "dds.cryp.keymat";
/// Alternative spelling used by some DDS-Security implementations.
pub const legacy_key_material_property = "key_material";

pub const master_key_size = 32;
/// AES256-GCM wire value of CryptoTransformKind.
pub const aes256_gcm_kind: [4]u8 = .{ 0, 0, 0, 4 };

pub const Error = exchange.Error || std.mem.Allocator.Error || error{
    InvalidTokenClass,
    MissingKeyMaterial,
};

pub const KeyExchangeMaterial = struct {
    master_salt: [32]u8,
    master_sender_key: [32]u8,

    pub fn toKeyMaterial(self: *const KeyExchangeMaterial) exchange.KeyMaterialAesGcmGmac {
        return .{
            .transformation_kind = aes256_gcm_kind,
            .master_salt = &self.master_salt,
            .sender_key_id = .{ 0, 0, 0, 0 },
            .master_sender_key = &self.master_sender_key,
            .receiver_specific_key_id = .{ 0, 0, 0, 0 },
            .master_receiver_specific_key = &.{},
        };
    }
};

/// Derive the participant-to-participant key exchange material.
pub fn deriveKeyExchangeMaterial(
    shared_secret: *const [32]u8,
    challenge1: *const [32]u8,
    challenge2: *const [32]u8,
) KeyExchangeMaterial {
    var salt_input: [32 + kx_salt_cookie.len + 32]u8 = undefined;
    @memcpy(salt_input[0..32], challenge1);
    @memcpy(salt_input[32..][0..kx_salt_cookie.len], kx_salt_cookie);
    @memcpy(salt_input[32 + kx_salt_cookie.len ..][0..32], challenge2);
    var salt_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&salt_input, &salt_hash, .{});

    var key_input: [32 + kx_key_cookie.len + 32]u8 = undefined;
    @memcpy(key_input[0..32], challenge2);
    @memcpy(key_input[32..][0..kx_key_cookie.len], kx_key_cookie);
    @memcpy(key_input[32 + kx_key_cookie.len ..][0..32], challenge1);
    var key_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&key_input, &key_hash, .{});

    var material: KeyExchangeMaterial = undefined;
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, shared_secret, &salt_hash);
    @memcpy(&material.master_salt, &mac);
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, shared_secret, &key_hash);
    @memcpy(&material.master_sender_key, &mac);
    return material;
}

/// Build a `DDS:Crypto:AES_GCM_GMAC` token carrying key material.
pub fn buildCryptoToken(
    arena: std.mem.Allocator,
    key_material: exchange.KeyMaterialAesGcmGmac,
) Error!exchange.DataHolder {
    const encoded = try exchange.encodeKeyMaterial(arena, key_material, .big);
    const properties = try arena.alloc(exchange.BinaryProperty, 1);
    properties[0] = .{ .name = key_material_property, .value = encoded };
    return .{ .class_id = crypto_token_class_id, .binary_properties = properties };
}

/// Parse key material from a `DDS:Crypto:AES_GCM_GMAC` token. The returned
/// slices point into the token's binary property buffer.
pub fn parseCryptoToken(token: exchange.DataHolder) Error!exchange.KeyMaterialAesGcmGmac {
    if (!std.mem.eql(u8, token.class_id, crypto_token_class_id)) return error.InvalidTokenClass;
    const value = exchange.findBinaryProperty(token, key_material_property) orelse
        exchange.findBinaryProperty(token, legacy_key_material_property) orelse
        return error.MissingKeyMaterial;
    return exchange.decodeKeyMaterial(value, .big);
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

// Produced by OpenSSL SHA-256/HMAC following the DDS-Security 1.1
// key-exchange derivation (CycloneDDS calculate_kx_keys).

const oracle_shared_secret =
    "80 81 82 83 84 85 86 87 88 89 8a 8b 8c 8d 8e 8f " ++
    "90 91 92 93 94 95 96 97 98 99 9a 9b 9c 9d 9e 9f ";

const oracle_challenge1 =
    "40 41 42 43 44 45 46 47 48 49 4a 4b 4c 4d 4e 4f " ++
    "50 51 52 53 54 55 56 57 58 59 5a 5b 5c 5d 5e 5f ";

const oracle_challenge2 =
    "20 21 22 23 24 25 26 27 28 29 2a 2b 2c 2d 2e 2f " ++
    "30 31 32 33 34 35 36 37 38 39 3a 3b 3c 3d 3e 3f ";

const oracle_master_salt =
    "53 af 0c 47 71 ff 55 86 0e fa 6f 99 66 4f a4 9d " ++
    "1c f8 95 55 34 a4 a0 70 65 d0 af 12 e5 cb d2 6f ";

const oracle_master_sender_key =
    "0c 53 43 de 00 30 fe ef ec 79 25 11 c6 a9 83 a2 " ++
    "1b a2 be 6d 20 4c 1f 47 9d 23 52 51 47 6d 9c 18 ";

test "security key exchange: derivation matches DDS-Security tables 67/68" {
    const shared = hexBytes(oracle_shared_secret);
    const challenge1 = hexBytes(oracle_challenge1);
    const challenge2 = hexBytes(oracle_challenge2);

    const material = deriveKeyExchangeMaterial(&shared, &challenge1, &challenge2);
    try testing.expectEqualSlices(u8, &hexBytes(oracle_master_salt), &material.master_salt);
    try testing.expectEqualSlices(u8, &hexBytes(oracle_master_sender_key), &material.master_sender_key);

    const km = material.toKeyMaterial();
    try testing.expectEqual(@as(u32, 4), km.transformKind().?);
    try testing.expectEqualSlices(u8, &material.master_salt, km.master_salt);
    try testing.expectEqualSlices(u8, &material.master_sender_key, km.master_sender_key);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, &km.sender_key_id);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, &km.receiver_specific_key_id);
}

test "security key exchange: crypto token round trip" {
    const shared = hexBytes(oracle_shared_secret);
    const challenge1 = hexBytes(oracle_challenge1);
    const challenge2 = hexBytes(oracle_challenge2);
    const material = deriveKeyExchangeMaterial(&shared, &challenge1, &challenge2);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token = try buildCryptoToken(arena, material.toKeyMaterial());
    try testing.expectEqualStrings(crypto_token_class_id, token.class_id);
    try testing.expectEqual(@as(usize, 1), token.binary_properties.len);

    const encoded = try exchange.encodeDataHolder(testing.allocator, token, .big);
    defer testing.allocator.free(encoded);
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const decoded = try exchange.decodeDataHolder(arena2.allocator(), encoded, .big);
    const parsed = try parseCryptoToken(decoded);
    try testing.expectEqual(@as(u32, 4), parsed.transformKind().?);
    try testing.expectEqualSlices(u8, &material.master_salt, parsed.master_salt);
    try testing.expectEqualSlices(u8, &material.master_sender_key, parsed.master_sender_key);

    var bad_class = decoded;
    bad_class.class_id = "DDS:Crypto:other";
    try testing.expectError(error.InvalidTokenClass, parseCryptoToken(bad_class));

    var missing = decoded;
    missing.binary_properties = &.{};
    try testing.expectError(error.MissingKeyMaterial, parseCryptoToken(missing));
}
