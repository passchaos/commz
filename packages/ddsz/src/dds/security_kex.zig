//! DDS-Security ECDH prime256v1 key agreement.
//!
//! The builtin PKI-DH authentication plugin represents an ECDH public key as
//! an uncompressed SEC1 point (0x04 || X || Y, 65 bytes) and derives the
//! shared secret as SHA-256 over the ECDH x-coordinate. Both match CycloneDDS
//! 0.10.5's `dh_public_key_to_oct` and `generate_shared_secret`.
//!
//! This module provides key generation, public-key import/export and shared
//! secret derivation on top of vail's constant-schedule P-256 arithmetic.

const std = @import("std");
const vail = @import("vail");

pub const secret_key_size = 32;
pub const public_key_size = 65;
pub const shared_secret_size = 32;

pub const Error = error{
    InvalidSecretKey,
    InvalidPublicKey,
    KeyAgreementFailed,
};

/// Uncompressed SEC1 P-256 public key.
pub const PublicKey = struct {
    bytes: [public_key_size]u8,

    pub fn fromSec1(bytes: []const u8) Error!PublicKey {
        if (bytes.len != public_key_size or bytes[0] != 0x04) return error.InvalidPublicKey;
        var key: PublicKey = undefined;
        @memcpy(&key.bytes, bytes);
        return key;
    }

    pub fn slice(self: *const PublicKey) []const u8 {
        return &self.bytes;
    }
};

/// An ephemeral P-256 key pair used for one handshake.
pub const KeyPair = struct {
    secret: [secret_key_size]u8,
    public: PublicKey,

    /// Generate a key pair from the supplied randomness. Non-canonical or
    /// zero scalars are rejected by vail and retried.
    pub fn generate(random: std.Random) Error!KeyPair {
        var attempts: usize = 0;
        while (attempts < 16) : (attempts += 1) {
            var secret: [secret_key_size]u8 = undefined;
            random.bytes(&secret);
            const public_bytes = vail.crypto.p256.ecdhPublicKey(secret) catch continue;
            return .{ .secret = secret, .public = .{ .bytes = public_bytes } };
        }
        return error.InvalidSecretKey;
    }

    pub fn fromSecret(secret: [secret_key_size]u8) Error!KeyPair {
        const public_bytes = vail.crypto.p256.ecdhPublicKey(secret) catch |err| return switch (err) {
            error.InvalidSecretKey => error.InvalidSecretKey,
            else => error.KeyAgreementFailed,
        };
        return .{ .secret = secret, .public = .{ .bytes = public_bytes } };
    }

    /// Zero the private scalar. The public key remains valid.
    pub fn deinit(self: *KeyPair) void {
        std.crypto.secureZero(u8, &self.secret);
    }

    /// Derive the DDS-Security shared secret: SHA-256 of the ECDH
    /// x-coordinate.
    pub fn sharedSecret(self: *const KeyPair, peer: PublicKey) Error![shared_secret_size]u8 {
        const x = vail.crypto.p256.ecdhSharedSecret(self.secret, &peer.bytes) catch |err| return switch (err) {
            error.InvalidSecretKey => error.InvalidSecretKey,
            error.InvalidPublicKey => error.InvalidPublicKey,
            error.KeyAgreementFailed => error.KeyAgreementFailed,
        };
        var hash: [shared_secret_size]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&x, &hash, .{});
        return hash;
    }
};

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

// Produced by CycloneDDS 0.10.5 (dh_public_key_to_oct) and OpenSSL
// EVP_PKEY_derive for the P-256 keys below.

const oracle_secret_a =
    "4b f8 fa bc 4b 78 9c eb b5 b1 8f 86 2f 77 61 c3 " ++
    "89 f0 4f 2e 23 2c d8 02 15 11 ed 99 44 ac 5e bc ";

const oracle_secret_b =
    "58 35 44 a7 b6 75 8c 86 13 45 27 ad be 9d c6 c7 " ++
    "1b d4 9f 5d be 37 49 4a 9e 35 83 f7 07 a1 32 8c ";

const oracle_public_a =
    "04 c8 2b a4 f2 08 0c 00 aa 50 c7 80 24 fc ff d5 " ++
    "9e 6f 5a e9 43 68 d3 66 bd f1 f2 01 9a 45 20 01 " ++
    "7e 11 98 a4 73 a8 72 ba ae 95 ff 0d 34 66 ab 60 " ++
    "0c 8e a9 90 97 42 a9 90 78 4f e8 5c 92 61 6c b4 " ++
    "cb ";

const oracle_public_b =
    "04 79 c1 29 0d bb 49 f3 71 12 d6 b0 cb 01 26 6b " ++
    "b6 05 a4 4f 15 2e c0 d3 32 d2 48 e2 26 2d 35 8c " ++
    "f8 49 84 a4 d8 e6 b4 a1 e8 ac 9b 0f d5 9e 52 70 " ++
    "4f a6 50 78 bb 2e ea 9d 46 c9 87 41 23 79 41 1b " ++
    "f5 ";

const oracle_shared_secret =
    "68 98 bd 28 d3 b8 7f 39 68 e2 50 e8 43 d1 8f b2 " ++
    "62 44 a7 1f ad 2b 93 82 cc ab 0b 96 7e 99 51 7f ";

test "security kex: public keys match CycloneDDS SEC1 encoding" {
    var a = try KeyPair.fromSecret(hexBytes(oracle_secret_a));
    defer a.deinit();
    var b = try KeyPair.fromSecret(hexBytes(oracle_secret_b));
    defer b.deinit();

    try testing.expectEqualSlices(u8, &hexBytes(oracle_public_a), &a.public.bytes);
    try testing.expectEqualSlices(u8, &hexBytes(oracle_public_b), &b.public.bytes);
    try testing.expectEqual(@as(u8, 0x04), a.public.bytes[0]);
}

test "security kex: shared secret matches CycloneDDS SHA-256 derivation" {
    var a = try KeyPair.fromSecret(hexBytes(oracle_secret_a));
    defer a.deinit();
    var b = try KeyPair.fromSecret(hexBytes(oracle_secret_b));
    defer b.deinit();

    const expected = hexBytes(oracle_shared_secret);
    try testing.expectEqualSlices(u8, &expected, &try a.sharedSecret(b.public));
    try testing.expectEqualSlices(u8, &expected, &try b.sharedSecret(a.public));
}

test "security kex: generated key pairs agree" {
    var prng = std.Random.DefaultPrng.init(0x4d44535a);
    var a = try KeyPair.generate(prng.random());
    defer a.deinit();
    var b = try KeyPair.generate(prng.random());
    defer b.deinit();

    const ab = try a.sharedSecret(b.public);
    const ba = try b.sharedSecret(a.public);
    try testing.expectEqualSlices(u8, &ab, &ba);
    try testing.expectEqual(@as(u8, 0x04), b.public.bytes[0]);
}

test "security kex: invalid public keys are rejected" {
    var a = try KeyPair.fromSecret(hexBytes(oracle_secret_a));
    defer a.deinit();

    try testing.expectError(error.InvalidPublicKey, PublicKey.fromSec1(&[_]u8{ 0x04, 0x00 }));
    try testing.expectError(error.InvalidPublicKey, PublicKey.fromSec1(&([_]u8{0x05} ++ [_]u8{0} ** 64)));

    // The all-zero point is not on the curve.
    const zero_point = PublicKey{ .bytes = [_]u8{0} ** public_key_size };
    try testing.expectError(error.InvalidPublicKey, a.sharedSecret(zero_point));
}

test "security kex: deinit clears the private scalar" {
    var a = try KeyPair.fromSecret(hexBytes(oracle_secret_a));
    a.deinit();
    try testing.expectEqualSlices(u8, &[_]u8{0} ** secret_key_size, &a.secret);
}
