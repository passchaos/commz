//! DDS-Security X.509 identity certificates.
//!
//! Parses DER/PEM identity certificates, extracts the RSA or P-256 public
//! key used by the PKI-DH authentication plugin, validates certificate
//! chains, builds the SPDP identity token, and verifies handshake signatures
//! with the peer certificate.
//!
//! Subject names use OpenSSL-compatible RFC 2253 formatting (vail); CycloneDDS
//! advertises the legacy `X509_NAME_oneline` form, which only affects the
//! informational `dds.cert.sn`/`dds.ca.sn` properties.

const std = @import("std");
const vail = @import("vail");
const exchange = @import("security_exchange.zig");
const handshake = @import("security_handshake.zig");
const kex = @import("security_kex.zig");

pub const identity_token_class_id = "DDS:Auth:PKI-DH:1.0";
pub const prop_cert_sn = "dds.cert.sn";
pub const prop_cert_algo = "dds.cert.algo";
pub const prop_ca_sn = "dds.ca.sn";
pub const prop_ca_algo = "dds.ca.algo";

pub const Error = handshake.Error || kex.Error || error{
    InvalidPem,
    InvalidCertificate,
    CertificateNotYetValid,
    CertificateExpired,
    UnsupportedKeyAlgorithm,
    UnsupportedCurve,
};

/// Public key algorithms supported by the builtin PKI-DH plugin.
pub const KeyAlgorithm = enum {
    rsa_2048,
    ec_prime256v1,
};

pub const PublicKey = union(KeyAlgorithm) {
    /// Unsigned big-endian RSA components, borrowed from the certificate.
    rsa_2048: struct {
        modulus: []const u8,
        exponent: []const u8,
    },
    /// Uncompressed SEC1 point.
    ec_prime256v1: kex.PublicKey,
};

pub const Certificate = struct {
    /// DER bytes; borrowed, must outlive the parsed view.
    der: []const u8,
    parsed: vail.x509.certificate.Parsed,

    pub fn parseDer(der: []const u8) Error!Certificate {
        const parsed = vail.x509.certificate.parse(der) catch return error.InvalidCertificate;
        return .{ .der = der, .parsed = parsed };
    }

    /// Extract the certificate public key in the form used by the handshake.
    pub fn publicKey(self: *const Certificate) Error!PublicKey {
        switch (self.parsed.standard.pub_key_algo) {
            .rsaEncryption => {
                const components = std.crypto.Certificate.rsa.PublicKey.parseDer(self.parsed.pubKey()) catch
                    return error.InvalidCertificate;
                if (components.modulus.len != 256) return error.UnsupportedKeyAlgorithm;
                return .{ .rsa_2048 = .{
                    .modulus = components.modulus,
                    .exponent = components.exponent,
                } };
            },
            .X9_62_id_ecPublicKey => |curve| {
                if (curve != .X9_62_prime256v1) return error.UnsupportedCurve;
                const key = kex.PublicKey.fromSec1(self.parsed.pubKey()) catch
                    return error.InvalidCertificate;
                return .{ .ec_prime256v1 = key };
            },
            else => return error.UnsupportedKeyAlgorithm,
        }
    }

    /// CycloneDDS identity-token algorithm name (`dds.cert.algo`).
    pub fn algorithmName(self: *const Certificate) Error![]const u8 {
        return switch (try self.publicKey()) {
            .rsa_2048 => "RSA-2048",
            .ec_prime256v1 => "EC-prime256v1",
        };
    }

    /// Render the subject as `CN=...,O=...` for the informational
    /// `dds.cert.sn`/`dds.ca.sn` token properties.
    pub fn subjectNameAlloc(self: *const Certificate, allocator: std.mem.Allocator) Error![]u8 {
        const name_der = self.parsed.subject();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);

        // std's parsed subject may be the Name value (RDN list) or the full
        // Name SEQUENCE; accept both.
        var rdn_bytes = name_der;
        if (name_der.len >= 2 and name_der[0] == 0x30) {
            var pos: usize = 0;
            const sequence = try readTlv(name_der, &pos);
            rdn_bytes = sequence.value;
        }
        var rdn_pos: usize = 0;
        while (rdn_pos < rdn_bytes.len) {
            const rdn = try readTlv(rdn_bytes, &rdn_pos);
            if (rdn.tag != 0x31) return error.InvalidCertificate;
            var attr_pos: usize = 0;
            while (attr_pos < rdn.value.len) {
                const attribute = try readTlv(rdn.value, &attr_pos);
                if (attribute.tag != 0x30) return error.InvalidCertificate;
                var inner: usize = 0;
                const oid = try readTlv(attribute.value, &inner);
                const value = try readTlv(attribute.value, &inner);
                const label = oidLabel(oid.value) orelse continue;
                if (out.items.len != 0) try out.appendSlice(allocator, ", ");
                try out.appendSlice(allocator, label);
                try out.append(allocator, '=');
                try out.appendSlice(allocator, value.value);
            }
        }
        if (out.items.len == 0) return error.InvalidCertificate;
        return out.toOwnedSlice(allocator);
    }

    pub fn checkValidity(self: *const Certificate, now_seconds: i64) Error!void {
        if (now_seconds < 0) return error.CertificateNotYetValid;
        const now: u64 = @intCast(now_seconds);
        const validity = self.parsed.standard.validity;
        if (now < validity.not_before) return error.CertificateNotYetValid;
        if (now > validity.not_after) return error.CertificateExpired;
    }

    /// Verify the certificate signature and validity against an issuer.
    pub fn verifyChain(self: *const Certificate, issuer: *const Certificate, now_seconds: i64) Error!void {
        try self.checkValidity(now_seconds);
        self.parsed.verify(issuer.parsed, now_seconds) catch |err| return switch (err) {
            error.CertificateNotYetValid => error.CertificateNotYetValid,
            error.CertificateExpired => error.CertificateExpired,
            else => error.InvalidCertificate,
        };
    }
};

const Tlv = struct {
    tag: u8,
    value: []const u8,
};

fn readTlv(bytes: []const u8, pos: *usize) Error!Tlv {
    if (pos.* + 2 > bytes.len) return error.InvalidCertificate;
    const tag = bytes[pos.*];
    var length: usize = bytes[pos.* + 1];
    var header: usize = 2;
    if (length & 0x80 != 0) {
        const count = length & 0x7f;
        if (count == 0 or count > 4 or pos.* + 2 + count > bytes.len)
            return error.InvalidCertificate;
        length = 0;
        for (bytes[pos.* + 2 ..][0..count]) |byte| length = (length << 8) | byte;
        header += count;
    }
    if (pos.* + header + length > bytes.len) return error.InvalidCertificate;
    const value = bytes[pos.* + header ..][0..length];
    pos.* += header + length;
    return .{ .tag = tag, .value = value };
}

fn oidLabel(oid: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, oid, &[_]u8{ 0x55, 0x04, 0x03 })) return "CN";
    if (std.mem.eql(u8, oid, &[_]u8{ 0x55, 0x04, 0x0a })) return "O";
    if (std.mem.eql(u8, oid, &[_]u8{ 0x55, 0x04, 0x0b })) return "OU";
    if (std.mem.eql(u8, oid, &[_]u8{ 0x55, 0x04, 0x06 })) return "C";
    if (std.mem.eql(u8, oid, &[_]u8{ 0x55, 0x04, 0x07 })) return "L";
    if (std.mem.eql(u8, oid, &[_]u8{ 0x55, 0x04, 0x08 })) return "ST";
    return null;
}

fn wrapSequence(allocator: std.mem.Allocator, contents: []const u8) Error![]u8 {
    var length_bytes: [5]u8 = undefined;
    var length_len: usize = 1;
    if (contents.len < 0x80) {
        length_bytes[0] = @intCast(contents.len);
    } else {
        var value = contents.len;
        var bytes: [4]u8 = undefined;
        var count: usize = 0;
        while (value != 0) : (value >>= 8) {
            bytes[count] = @intCast(value & 0xff);
            count += 1;
        }
        length_bytes[0] = 0x80 | @as(u8, @intCast(count));
        for (0..count) |i| length_bytes[1 + i] = bytes[count - 1 - i];
        length_len = 1 + count;
    }
    const out = try allocator.alloc(u8, 1 + length_len + contents.len);
    out[0] = 0x30;
    @memcpy(out[1..][0..length_len], length_bytes[0..length_len]);
    @memcpy(out[1 + length_len ..], contents);
    return out;
}

/// Encode DER as a PEM `CERTIFICATE` block with 64-column base64 lines.
/// CycloneDDS carries the identity certificate in the handshake `c.id`
/// property in PEM form.
pub fn derToPem(allocator: std.mem.Allocator, der: []const u8) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "-----BEGIN CERTIFICATE-----\n");
    const encoder = std.base64.standard.Encoder;
    var i: usize = 0;
    while (i < der.len) : (i += 48) {
        const chunk = der[i..@min(i + 48, der.len)];
        const line_len = encoder.calcSize(chunk.len);
        const line = try out.addManyAsSlice(allocator, line_len + 1);
        _ = encoder.encode(line[0..line_len], chunk);
        line[line_len] = '\n';
    }
    try out.appendSlice(allocator, "-----END CERTIFICATE-----\n");
    return out.toOwnedSlice(allocator);
}

/// Parse a certificate that may be DER or PEM. PEM input is decoded with
/// `allocator`; the returned view borrows the decoded DER, so `allocator`
/// must keep it alive (use an arena).
pub fn parseAny(allocator: std.mem.Allocator, bytes: []const u8) Error!Certificate {
    if (std.mem.indexOf(u8, bytes, "-----BEGIN CERTIFICATE-----") != null) {
        const der = try decodePem(allocator, bytes);
        return Certificate.parseDer(der);
    }
    return Certificate.parseDer(bytes);
}

/// DDS-Security adjusted participant GUID prefix (CycloneDDS
/// `get_adjusted_participant_guid`): the first six bytes pack SHA-256 of the
/// DER subject name with the 0x80 flag, the last six are SHA-256 of the
/// candidate prefix. The result is the participant GUID prefix used on the
/// wire when security is enabled.
pub fn adjustedGuidPrefix(
    allocator: std.mem.Allocator,
    certificate: *const Certificate,
    candidate: [12]u8,
) Error![12]u8 {
    const subject_der = try wrapSequence(allocator, certificate.parsed.subject());
    defer allocator.free(subject_der);

    var high: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(subject_der, &high, .{});
    var low: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&candidate, &low, .{});

    var prefix: [12]u8 = undefined;
    var carry: u8 = 0x80;
    for (0..6) |i| {
        prefix[i] = carry | (high[i] >> 1);
        carry = high[i] << 7;
    }
    for (0..6) |i| prefix[i + 6] = low[i];
    return prefix;
}

/// Decode a single PEM `CERTIFICATE` block into DER. The caller owns the
/// returned buffer.
pub fn decodePem(allocator: std.mem.Allocator, pem: []const u8) Error![]u8 {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    const begin = std.mem.indexOf(u8, pem, begin_marker) orelse return error.InvalidPem;
    const body_start = begin + begin_marker.len;
    const end = std.mem.indexOfPos(u8, pem, body_start, end_marker) orelse return error.InvalidPem;

    var base64: std.ArrayListUnmanaged(u8) = .empty;
    defer base64.deinit(allocator);
    for (pem[body_start..end]) |c| {
        switch (c) {
            ' ', '\t', '\r', '\n' => continue,
            else => try base64.append(allocator, c),
        }
    }

    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(base64.items) catch return error.InvalidPem;
    const der = try allocator.alloc(u8, size);
    errdefer allocator.free(der);
    decoder.decode(der, base64.items) catch return error.InvalidPem;
    return der;
}

/// Build the SPDP `DDS:Auth:PKI-DH:1.0` identity token advertised by a
/// participant. Strings are allocated from `arena`.
pub fn buildIdentityToken(
    arena: std.mem.Allocator,
    certificate: *const Certificate,
    ca: *const Certificate,
) Error!exchange.DataHolder {
    const properties = try arena.alloc(exchange.Property, 4);
    properties[0] = .{ .name = prop_cert_sn, .value = try certificate.subjectNameAlloc(arena) };
    properties[1] = .{ .name = prop_cert_algo, .value = try certificate.algorithmName() };
    properties[2] = .{ .name = prop_ca_sn, .value = try ca.subjectNameAlloc(arena) };
    properties[3] = .{ .name = prop_ca_algo, .value = try ca.algorithmName() };
    return .{ .class_id = identity_token_class_id, .properties = properties };
}

/// Serialize the SPDP identity token (PID 0x1001) for a participant. The
/// parameter list carries the DataHolder in its own byte order.
pub fn encodeSpdpIdentityToken(
    gpa: std.mem.Allocator,
    certificate: *const Certificate,
    ca: *const Certificate,
    endian: std.builtin.Endian,
) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const token = try buildIdentityToken(arena_state.allocator(), certificate, ca);
    return exchange.encodeDataHolder(gpa, token, endian);
}

fn verifySignature(
    certificate: *const Certificate,
    algorithm: []const u8,
    payload: []const u8,
    signature: []const u8,
) Error!void {
    const algorithm_name = handshake.propertyString(algorithm);
    if (std.mem.eql(u8, algorithm_name, handshake.dsign_rsa_pss_sha256)) {
        const key = switch (try certificate.publicKey()) {
            .rsa_2048 => |key| key,
            else => return error.UnsupportedKeyAlgorithm,
        };
        try handshake.verifyRsaPssSha256(key.modulus, key.exponent, payload, signature);
    } else if (std.mem.eql(u8, algorithm_name, handshake.dsign_ecdsa_sha256)) {
        const key = switch (try certificate.publicKey()) {
            .ec_prime256v1 => |key| key,
            else => return error.UnsupportedKeyAlgorithm,
        };
        try handshake.verifyEcdsaSha256(key.slice(), payload, signature);
    } else {
        return error.UnsupportedSignatureAlgorithm;
    }
}

/// Verify a reply signature over explicit fields (used when a peer omits the
/// optional hash/dh properties and the caller substitutes its own values).
pub fn verifyReplySignatureFields(
    arena: std.mem.Allocator,
    certificate: *const Certificate,
    fields: handshake.SignatureFields,
    signature: []const u8,
    algorithm: []const u8,
) Error!void {
    const payload = try handshake.replySignaturePayload(arena, fields);
    defer arena.free(payload);
    try verifySignature(certificate, algorithm, payload, signature);
}

/// Verify a reply token signature with the peer's identity certificate.
pub fn verifyReplySignature(
    arena: std.mem.Allocator,
    certificate: *const Certificate,
    token: exchange.DataHolder,
) Error!void {
    const algorithm = exchange.findBinaryProperty(token, handshake.prop_c_dsign_algo) orelse
        return error.MissingProperty;
    const signature = exchange.findBinaryProperty(token, handshake.prop_signature) orelse
        return error.MissingProperty;
    const fields = try handshake.tokenSignatureFields(token);
    try verifyReplySignatureFields(arena, certificate, fields, signature, algorithm);
}

/// Verify a final signature over explicit fields.
pub fn verifyFinalSignatureFields(
    arena: std.mem.Allocator,
    certificate: *const Certificate,
    fields: handshake.SignatureFields,
    signature: []const u8,
    algorithm: []const u8,
) Error!void {
    const payload = try handshake.finalSignaturePayload(arena, fields);
    defer arena.free(payload);
    try verifySignature(certificate, algorithm, payload, signature);
}

/// Verify a final token signature. The negotiated signature algorithm comes
/// from the preceding handshake messages.
pub fn verifyFinalSignature(
    arena: std.mem.Allocator,
    certificate: *const Certificate,
    algorithm: []const u8,
    token: exchange.DataHolder,
) Error!void {
    const signature = exchange.findBinaryProperty(token, handshake.prop_signature) orelse
        return error.MissingProperty;
    const fields = try handshake.tokenSignatureFields(token);
    try verifyFinalSignatureFields(arena, certificate, fields, signature, algorithm);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const test_ca_der = @embedFile("testdata/test_ca.der");
const test_ca_pem = @embedFile("testdata/test_ca.pem");
const test_rsa_leaf_der = @embedFile("testdata/test_rsa_leaf.der");
const test_ec_leaf_der = @embedFile("testdata/test_ec_leaf.der");
const test_rsa_leaf_reply_sig = @embedFile("testdata/test_rsa_leaf_reply.sig");
const test_ec_leaf_reply_sig = @embedFile("testdata/test_ec_leaf_reply.sig");

fn sequenceBytes(comptime start: u8, comptime len: usize) [len]u8 {
    var out: [len]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = start +% @as(u8, @intCast(i));
    return out;
}

fn oracleReplyFields() handshake.SignatureFields {
    const S = struct {
        var hash_c1 = sequenceBytes(0x60, 32);
        var hash_c2 = sequenceBytes(0x10, 32);
        var challenge1 = sequenceBytes(0x40, 32);
        var challenge2 = sequenceBytes(0x20, 32);
        var dh1 = [_]u8{ 0x50, 0x51, 0x52, 0x53 };
        var dh2 = [_]u8{ 0x30, 0x31, 0x32, 0x33 };
    };
    return .{
        .hash_c1 = &S.hash_c1,
        .challenge1 = &S.challenge1,
        .dh1 = &S.dh1,
        .hash_c2 = &S.hash_c2,
        .challenge2 = &S.challenge2,
        .dh2 = &S.dh2,
    };
}

fn buildTestReplyToken(
    arena: std.mem.Allocator,
    certificate_der: []const u8,
    algorithm: []const u8,
    signature: []const u8,
) !exchange.DataHolder {
    const fields = oracleReplyFields();
    return exchange.DataHolder{
        .class_id = exchange.handshake_reply_token_class_id,
        .binary_properties = try arena.dupe(exchange.BinaryProperty, &.{
            .{ .name = handshake.prop_c_id, .value = certificate_der },
            .{ .name = handshake.prop_c_dsign_algo, .value = algorithm },
            .{ .name = handshake.prop_hash_c2, .value = fields.hash_c2 },
            .{ .name = handshake.prop_challenge2, .value = fields.challenge2 },
            .{ .name = handshake.prop_dh2, .value = fields.dh2 },
            .{ .name = handshake.prop_challenge1, .value = fields.challenge1 },
            .{ .name = handshake.prop_dh1, .value = fields.dh1 },
            .{ .name = handshake.prop_hash_c1, .value = fields.hash_c1 },
            .{ .name = handshake.prop_signature, .value = signature },
        }),
    };
}

test "security cert: RSA and EC certificates parse with key metadata" {
    const rsa = try Certificate.parseDer(test_rsa_leaf_der);
    try testing.expectEqualStrings("RSA-2048", try rsa.algorithmName());
    switch (try rsa.publicKey()) {
        .rsa_2048 => |key| {
            try testing.expectEqual(@as(usize, 256), key.modulus.len);
            try testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0x00, 0x01 }, key.exponent);
        },
        else => return error.TestExpectedError,
    }

    const ec = try Certificate.parseDer(test_ec_leaf_der);
    try testing.expectEqualStrings("EC-prime256v1", try ec.algorithmName());
    switch (try ec.publicKey()) {
        .ec_prime256v1 => |key| try testing.expectEqual(@as(u8, 0x04), key.bytes[0]),
        else => return error.TestExpectedError,
    }
}

test "security cert: PEM decoding matches DER" {
    const der = try decodePem(testing.allocator, test_ca_pem);
    defer testing.allocator.free(der);
    try testing.expectEqualSlices(u8, test_ca_der, der);
    try testing.expectError(error.InvalidPem, decodePem(testing.allocator, "not a certificate"));
}

test "security cert: certificate chain and validity" {
    const ca = try Certificate.parseDer(test_ca_der);
    const rsa = try Certificate.parseDer(test_rsa_leaf_der);
    const ec = try Certificate.parseDer(test_ec_leaf_der);
    // The embedded certificates are valid from 2026-11 to 2036-11.
    const now = 1_800_000_000; // 2027-01-15
    try rsa.verifyChain(&ca, now);
    try ec.verifyChain(&ca, now);
    try testing.expectError(error.InvalidCertificate, rsa.verifyChain(&ec, now));

    try testing.expectError(error.CertificateExpired, rsa.checkValidity(2_200_000_000));
    try testing.expectError(error.CertificateNotYetValid, rsa.checkValidity(1_700_000_000));
}

test "security cert: identity token advertises subject and algorithm" {
    const ca = try Certificate.parseDer(test_ca_der);
    const rsa = try Certificate.parseDer(test_rsa_leaf_der);
    const ec = try Certificate.parseDer(test_ec_leaf_der);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token = try buildIdentityToken(arena, &rsa, &ca);
    try testing.expectEqualStrings(identity_token_class_id, token.class_id);
    try testing.expectEqual(@as(usize, 4), token.properties.len);
    try testing.expectEqualStrings(prop_cert_sn, token.properties[0].name);
    try testing.expectEqualStrings(prop_cert_algo, token.properties[1].name);
    try testing.expectEqualStrings(prop_ca_sn, token.properties[2].name);
    try testing.expectEqualStrings(prop_ca_algo, token.properties[3].name);
    try testing.expectEqualStrings("RSA-2048", token.properties[1].value);
    try testing.expectEqualStrings("RSA-2048", token.properties[3].value);
    try testing.expect(std.mem.indexOf(u8, token.properties[0].value, "CN=ddsz Test RSA") != null);
    try testing.expect(std.mem.indexOf(u8, token.properties[2].value, "CN=ddsz Test CA") != null);

    const ec_token = try buildIdentityToken(arena, &ec, &ca);
    try testing.expectEqualStrings("EC-prime256v1", ec_token.properties[1].value);

    // Wire round trip through the security serializer.
    const encoded = try exchange.encodeDataHolder(testing.allocator, token, .big);
    defer testing.allocator.free(encoded);
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const decoded = try exchange.decodeDataHolder(arena2.allocator(), encoded, .big);
    try testing.expectEqualStrings(identity_token_class_id, decoded.class_id);
    try testing.expectEqualStrings("RSA-2048", decoded.properties[1].value);
}

test "security cert: reply signature verified with RSA certificate" {
    const rsa = try Certificate.parseDer(test_rsa_leaf_der);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token = try buildTestReplyToken(arena, test_rsa_leaf_der, handshake.dsign_rsa_pss_sha256, test_rsa_leaf_reply_sig);
    try verifyReplySignature(arena, &rsa, token);

    var bad_signature: [256]u8 = undefined;
    @memcpy(&bad_signature, test_rsa_leaf_reply_sig);
    bad_signature[0] ^= 0x01;
    const bad_token = try buildTestReplyToken(arena, test_rsa_leaf_der, handshake.dsign_rsa_pss_sha256, &bad_signature);
    try testing.expectError(error.InvalidSignature, verifyReplySignature(arena, &rsa, bad_token));

    // An ECDSA algorithm with an RSA key is rejected.
    const wrong_algo = try buildTestReplyToken(arena, test_rsa_leaf_der, handshake.dsign_ecdsa_sha256, test_rsa_leaf_reply_sig);
    try testing.expectError(error.UnsupportedKeyAlgorithm, verifyReplySignature(arena, &rsa, wrong_algo));
}

test "security cert: reply signature verified with EC certificate" {
    const ec = try Certificate.parseDer(test_ec_leaf_der);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token = try buildTestReplyToken(arena, test_ec_leaf_der, handshake.dsign_ecdsa_sha256, test_ec_leaf_reply_sig);
    try verifyReplySignature(arena, &ec, token);

    var bad_signature: [72]u8 = undefined;
    @memcpy(&bad_signature, test_ec_leaf_reply_sig);
    bad_signature[10] ^= 0x01;
    const bad_token = try buildTestReplyToken(arena, test_ec_leaf_der, handshake.dsign_ecdsa_sha256, &bad_signature);
    try testing.expectError(error.InvalidSignature, verifyReplySignature(arena, &ec, bad_token));
}

test "security cert: SPDP identity token round trip" {
    const spdp = @import("../discovery/spdp.zig");
    const parameter = @import("../rtps/parameter.zig");

    const ca = try Certificate.parseDer(test_ca_der);
    const rsa = try Certificate.parseDer(test_rsa_leaf_der);
    const token_bytes = try encodeSpdpIdentityToken(testing.allocator, &rsa, &ca, .little);
    defer testing.allocator.free(token_bytes);

    const info = spdp.ParticipantInfo{
        .guid_prefix = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } },
        .builtin_endpoints = parameter.DEFAULT_BUILTIN_ENDPOINTS |
            parameter.BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_ANNOUNCER |
            parameter.BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_DETECTOR,
        .identity_token = token_bytes,
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try spdp.writeParticipantData(testing.allocator, &buf, info);

    const parsed = try spdp.parseParticipantData(buf.items);
    try testing.expect(parsed.has_identity_token);
    try testing.expectEqual(
        parameter.BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_ANNOUNCER |
            parameter.BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_DETECTOR,
        parsed.builtin_endpoints & (parameter.BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_ANNOUNCER |
            parameter.BUILTIN_ENDPOINT_PARTICIPANT_STATELESS_MESSAGE_DETECTOR),
    );

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const token = try exchange.decodeDataHolder(arena_state.allocator(), parsed.identity_token, .little);
    try testing.expectEqualStrings(identity_token_class_id, token.class_id);
    try testing.expectEqual(@as(usize, 4), token.properties.len);
    try testing.expectEqualStrings("RSA-2048", token.properties[1].value);
}

test "security cert: adjusted participant GUID prefix matches CycloneDDS" {
    const rsa = try Certificate.parseDer(test_rsa_leaf_der);
    const candidate = [12]u8{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b };
    const prefix = try adjustedGuidPrefix(testing.allocator, &rsa, candidate);
    // Oracle: OpenSSL i2d_X509_NAME + SHA-256 with the Cyclone bit packing.
    try testing.expectEqualSlices(u8, &[_]u8{
        0x9c, 0xd8, 0x99, 0xe7, 0x80, 0xba, 0xca, 0xa5, 0xea, 0xeb, 0x0a, 0x77,
    }, &prefix);
    // The flag bit marks the adjusted prefix.
    try testing.expect((prefix[0] & 0x80) != 0);
}


test "security cert: DER to PEM and parseAny round trip" {
    const rsa = try Certificate.parseDer(test_rsa_leaf_der);
    const pem = try derToPem(testing.allocator, test_rsa_leaf_der);
    defer testing.allocator.free(pem);
    try testing.expect(std.mem.startsWith(u8, pem, "-----BEGIN CERTIFICATE-----\n"));
    try testing.expect(std.mem.endsWith(u8, pem, "-----END CERTIFICATE-----\n"));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const from_pem = try parseAny(arena_state.allocator(), pem);
    try testing.expectEqualStrings(try rsa.algorithmName(), try from_pem.algorithmName());
    try testing.expectEqualSlices(u8, rsa.parsed.subject(), from_pem.parsed.subject());

    const from_der = try parseAny(arena_state.allocator(), test_rsa_leaf_der);
    try testing.expectEqualSlices(u8, rsa.parsed.subject(), from_der.parsed.subject());
}
