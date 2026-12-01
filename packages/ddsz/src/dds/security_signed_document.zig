//! Verification of DDS-Security signed configuration documents.
//!
//! Governance and permissions documents are XML payloads signed as
//! clear-signed S/MIME messages (PKCS#7 SignedData, detached). This module
//! extracts the signed content, verifies the SHA-256 message digest and the
//! signer signature against a configured CA, and returns the XML bytes.
//!
//! Both RSA PKCS#1 v1.5/SHA-256 and ECDSA P-256/SHA-256 signatures are
//! supported, matching the algorithms used by CycloneDDS and FastDDS.

const std = @import("std");
const vail = @import("vail");
const certmod = @import("security_cert.zig");

pub const VerifyError = std.mem.Allocator.Error || error{
    InvalidSignedDocument,
    UnsupportedAlgorithm,
    DigestMismatch,
    SignatureMismatch,
    InvalidCertificate,
    UnsupportedKeyAlgorithm,
};

fn mimeBoundary(input: []const u8) ?[]const u8 {
    const key = "boundary=\"";
    const pos = std.mem.indexOf(u8, input, key) orelse return null;
    const start = pos + key.len;
    const end = std.mem.indexOfPos(u8, input, start, "\"") orelse return null;
    if (end == start) return null;
    return input[start..end];
}

fn skipLineBreak(bytes: []const u8) []const u8 {
    if (std.mem.startsWith(u8, bytes, "\r\n")) return bytes[2..];
    if (std.mem.startsWith(u8, bytes, "\n")) return bytes[1..];
    return bytes;
}

fn stripLineBreak(bytes: []const u8) []const u8 {
    if (std.mem.endsWith(u8, bytes, "\r\n")) return bytes[0 .. bytes.len - 2];
    if (std.mem.endsWith(u8, bytes, "\n")) return bytes[0 .. bytes.len - 1];
    return bytes;
}

fn boundaryDelimiter(buffer: []u8, boundary: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "--{s}", .{boundary}) catch null;
}

/// Extract the MIME entity covered by the S/MIME signature: the first body
/// part including its MIME headers, without the line break that belongs to
/// the following boundary delimiter. This is the byte range hashed into the
/// PKCS#7 `messageDigest` attribute.
pub fn extractSignedContent(gpa: std.mem.Allocator, input: []const u8) VerifyError![]u8 {
    const boundary = mimeBoundary(input) orelse return error.InvalidSignedDocument;
    var delimiter_buf: [128]u8 = undefined;
    const delimiter = boundaryDelimiter(&delimiter_buf, boundary) orelse
        return error.InvalidSignedDocument;
    const first = std.mem.indexOf(u8, input, delimiter) orelse
        return error.InvalidSignedDocument;
    const part_start = first + delimiter.len;
    const second = std.mem.indexOfPos(u8, input, part_start, delimiter) orelse
        return error.InvalidSignedDocument;
    const part = skipLineBreak(input[part_start..second]);
    return gpa.dupe(u8, stripLineBreak(part));
}

fn extractSignatureDer(gpa: std.mem.Allocator, input: []const u8) VerifyError![]u8 {
    const boundary = mimeBoundary(input) orelse return error.InvalidSignedDocument;
    var delimiter_buf: [128]u8 = undefined;
    const delimiter = boundaryDelimiter(&delimiter_buf, boundary) orelse
        return error.InvalidSignedDocument;
    const first = std.mem.indexOf(u8, input, delimiter) orelse
        return error.InvalidSignedDocument;
    const second = std.mem.indexOfPos(u8, input, first + delimiter.len, delimiter) orelse
        return error.InvalidSignedDocument;
    var body = skipLineBreak(input[second + delimiter.len ..]);
    // Skip the signature part headers.
    if (std.mem.indexOf(u8, body, "\r\n\r\n")) |idx| {
        body = body[idx + 4 ..];
    } else if (std.mem.indexOf(u8, body, "\n\n")) |idx| {
        body = body[idx + 2 ..];
    } else {
        return error.InvalidSignedDocument;
    }
    const end = std.mem.indexOf(u8, body, delimiter) orelse body.len;
    return decodeBase64(gpa, stripLineBreak(body[0..end]));
}

fn decodeBase64(gpa: std.mem.Allocator, input: []const u8) VerifyError![]u8 {
    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(gpa);
    for (input) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        try compact.append(gpa, c);
    }
    const size = std.base64.standard.Decoder.calcSizeForSlice(compact.items) catch
        return error.InvalidSignedDocument;
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    std.base64.standard.Decoder.decode(out, compact.items) catch
        return error.InvalidSignedDocument;
    return out;
}

/// Decode a PKCS#7 signature provided either as DER or as a PEM `PKCS7`
/// block.
fn decodePkcs7(gpa: std.mem.Allocator, input: []const u8) VerifyError![]u8 {
    const begin = "-----BEGIN PKCS7-----";
    if (std.mem.indexOf(u8, input, begin)) |start| {
        const body_start = start + begin.len;
        const end = std.mem.indexOfPos(u8, input, body_start, "-----END PKCS7-----") orelse
            return error.InvalidSignedDocument;
        return decodeBase64(gpa, input[body_start..end]);
    }
    if (input.len != 0 and input[0] == 0x30) return gpa.dupe(u8, input);
    return error.InvalidSignedDocument;
}

const DerElement = struct {
    tag: u8,
    content: []const u8,
    /// Complete encoding (identifier, length and content).
    raw: []const u8,
};

const DerReader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn read(self: *DerReader) VerifyError!DerElement {
        if (self.pos >= self.bytes.len) return error.InvalidSignedDocument;
        const start = self.pos;
        const tag = self.bytes[self.pos];
        self.pos += 1;
        if (self.pos >= self.bytes.len) return error.InvalidSignedDocument;
        var length: usize = self.bytes[self.pos];
        self.pos += 1;
        if (length & 0x80 != 0) {
            const count = length & 0x7f;
            if (count == 0 or count > @sizeOf(usize) or self.pos + count > self.bytes.len)
                return error.InvalidSignedDocument;
            length = 0;
            for (self.bytes[self.pos .. self.pos + count]) |byte| {
                length = (length << 8) | byte;
            }
            self.pos += count;
        }
        if (length > self.bytes.len - self.pos) return error.InvalidSignedDocument;
        const content = self.bytes[self.pos .. self.pos + length];
        self.pos += length;
        return .{ .tag = tag, .content = content, .raw = self.bytes[start..self.pos] };
    }

    fn readTag(self: *DerReader, tag: u8) VerifyError!DerElement {
        const element = try self.read();
        if (element.tag != tag) return error.InvalidSignedDocument;
        return element;
    }

    fn atEnd(self: *const DerReader) bool {
        return self.pos >= self.bytes.len;
    }
};

const oid_signed_data = "\x2a\x86\x48\x86\xf7\x0d\x01\x07\x02";
const oid_data = "\x2a\x86\x48\x86\xf7\x0d\x01\x07\x01";
const oid_sha256 = "\x60\x86\x48\x01\x65\x03\x04\x02\x01";
const oid_message_digest = "\x2a\x86\x48\x86\xf7\x0d\x01\x09\x04";
const oid_content_type = "\x2a\x86\x48\x86\xf7\x0d\x01\x09\x03";
const oid_sha256_with_rsa = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0b";
const oid_rsa_encryption = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01";
const oid_ecdsa_with_sha256 = "\x2a\x86\x48\xce\x3d\x04\x03\x02";

const SignatureAlgorithm = enum { rsa_pkcs1v15_sha256, ecdsa_p256_sha256 };

const tag_integer = 0x02;
const tag_octet_string = 0x04;
const tag_oid = 0x06;
const tag_sequence = 0x30;
const tag_set = 0x31;
const tag_context_0 = 0xa0;
const tag_context_1 = 0xa1;

fn checkDigestAlgorithm(element: DerElement) VerifyError!void {
    var reader = DerReader{ .bytes = element.content };
    const algorithm = try reader.readTag(tag_oid);
    if (!std.mem.eql(u8, algorithm.content, oid_sha256)) return error.UnsupportedAlgorithm;
    if (!reader.atEnd()) _ = try reader.read(); // parameters (NULL)
    if (!reader.atEnd()) return error.InvalidSignedDocument;
}

fn checkSignatureAlgorithm(element: DerElement) VerifyError!SignatureAlgorithm {
    var reader = DerReader{ .bytes = element.content };
    const algorithm = try reader.readTag(tag_oid);
    if (std.mem.eql(u8, algorithm.content, oid_sha256_with_rsa) or
        std.mem.eql(u8, algorithm.content, oid_rsa_encryption))
        return .rsa_pkcs1v15_sha256;
    if (std.mem.eql(u8, algorithm.content, oid_ecdsa_with_sha256))
        return .ecdsa_p256_sha256;
    return error.UnsupportedAlgorithm;
}

const SignedData = struct {
    /// Embedded content, when the PKCS#7 object is not detached.
    content: ?[]const u8,
    message_digest: []const u8,
    /// Re-tagged signed attributes (SET OF Attribute), the actual signature
    /// input.
    signed_attrs: []u8,
    signature: []const u8,
    signature_algorithm: SignatureAlgorithm,
};

fn parseSignedData(gpa: std.mem.Allocator, der: []const u8) VerifyError!SignedData {
    var outer = DerReader{ .bytes = der };
    const content_info = try outer.readTag(tag_sequence);
    var ci = DerReader{ .bytes = content_info.content };
    const content_type = try ci.readTag(tag_oid);
    if (!std.mem.eql(u8, content_type.content, oid_signed_data))
        return error.InvalidSignedDocument;
    const wrapper = try ci.readTag(tag_context_0);
    var wrapper_reader = DerReader{ .bytes = wrapper.content };
    const signed_data_element = try wrapper_reader.readTag(tag_sequence);
    var sd = DerReader{ .bytes = signed_data_element.content };

    _ = try sd.readTag(tag_integer); // version
    const digest_algorithms = try sd.readTag(tag_set);
    var digest_reader = DerReader{ .bytes = digest_algorithms.content };
    const digest_algorithm = try digest_reader.readTag(tag_sequence);
    try checkDigestAlgorithm(digest_algorithm);

    const encap = try sd.readTag(tag_sequence);
    var encap_reader = DerReader{ .bytes = encap.content };
    const encap_type = try encap_reader.readTag(tag_oid);
    if (!std.mem.eql(u8, encap_type.content, oid_data))
        return error.InvalidSignedDocument;
    var embedded: ?[]const u8 = null;
    if (!encap_reader.atEnd()) {
        const content_wrapper = try encap_reader.readTag(tag_context_0);
        var wrapper_content = DerReader{ .bytes = content_wrapper.content };
        const octets = try wrapper_content.readTag(tag_octet_string);
        embedded = octets.content;
    }

    // Optional certificates [0] and CRLs [1]; the signer is authenticated
    // against the configured CA, so the embedded certificates are skipped.
    var signer_infos: ?DerElement = null;
    while (!sd.atEnd()) {
        const element = try sd.read();
        switch (element.tag) {
            tag_context_0, tag_context_1 => continue,
            tag_set => {
                signer_infos = element;
                break;
            },
            else => return error.InvalidSignedDocument,
        }
    }
    const infos = signer_infos orelse return error.InvalidSignedDocument;
    var infos_reader = DerReader{ .bytes = infos.content };
    const signer_info = try infos_reader.readTag(tag_sequence);
    var si = DerReader{ .bytes = signer_info.content };

    _ = try si.readTag(tag_integer); // version
    _ = try si.read(); // issuerAndSerialNumber or subjectKeyIdentifier
    const signer_digest = try si.readTag(tag_sequence);
    try checkDigestAlgorithm(signer_digest);

    var signed_attrs_raw: ?[]const u8 = null;
    if (!si.atEnd() and si.bytes[si.pos] == tag_context_0) {
        const attrs = try si.read();
        signed_attrs_raw = attrs.raw;
    }

    const signature_algorithm = try si.readTag(tag_sequence);
    const signature_kind = try checkSignatureAlgorithm(signature_algorithm);
    const signature = try si.readTag(tag_octet_string);

    const attrs = signed_attrs_raw orelse return error.InvalidSignedDocument;
    const message_digest = try findMessageDigest(attrs);

    // The signature covers the DER SET OF encoding, not the implicit [0].
    const signed_attrs = try gpa.dupe(u8, attrs);
    errdefer gpa.free(signed_attrs);
    signed_attrs[0] = tag_set;

    return .{
        .content = embedded,
        .message_digest = message_digest,
        .signed_attrs = signed_attrs,
        .signature = signature.content,
        .signature_algorithm = signature_kind,
    };
}

fn findMessageDigest(attrs_raw: []const u8) VerifyError![]const u8 {
    var attrs_reader = DerReader{ .bytes = attrs_raw };
    const attrs = try attrs_reader.readTag(tag_context_0);
    var reader = DerReader{ .bytes = attrs.content };
    var content_type_ok = false;
    var message_digest: ?[]const u8 = null;
    while (!reader.atEnd()) {
        const attribute = try reader.readTag(tag_sequence);
        var attribute_reader = DerReader{ .bytes = attribute.content };
        const attribute_type = try attribute_reader.readTag(tag_oid);
        const values = try attribute_reader.readTag(tag_set);
        if (std.mem.eql(u8, attribute_type.content, oid_content_type)) {
            var values_reader = DerReader{ .bytes = values.content };
            const value = try values_reader.readTag(tag_oid);
            if (!std.mem.eql(u8, value.content, oid_data))
                return error.InvalidSignedDocument;
            content_type_ok = true;
        } else if (std.mem.eql(u8, attribute_type.content, oid_message_digest)) {
            var values_reader = DerReader{ .bytes = values.content };
            const value = try values_reader.readTag(tag_octet_string);
            message_digest = value.content;
        }
    }
    // RFC 5652 §5.3 requires both attributes in signedAttrs.
    if (!content_type_ok) return error.InvalidSignedDocument;
    return message_digest orelse error.InvalidSignedDocument;
}

fn copyDerInteger(bytes: []const u8, out: *[32]u8) VerifyError!void {
    const value = std.mem.trimStart(u8, bytes, "\x00");
    if (value.len > out.len) return error.InvalidSignedDocument;
    @memset(out, 0);
    @memcpy(out[out.len - value.len ..], value);
}

fn ecdsaSignatureFromDer(
    der: []const u8,
) VerifyError!std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature {
    var reader = DerReader{ .bytes = der };
    const sequence = try reader.readTag(tag_sequence);
    var inner = DerReader{ .bytes = sequence.content };
    const r = try inner.readTag(tag_integer);
    const s = try inner.readTag(tag_integer);
    var signature: std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature = undefined;
    try copyDerInteger(r.content, &signature.r);
    try copyDerInteger(s.content, &signature.s);
    return signature;
}

/// Verify a PKCS#7 SignedData document against `trusted_ca_der` and return
/// the signed content. The input may be a clear-signed S/MIME message
/// (detached signature, the DDS-Security wire form) or a DER/PEM PKCS#7
/// object with embedded content.
pub fn verifySignedDocument(
    gpa: std.mem.Allocator,
    input: []const u8,
    trusted_ca_der: []const u8,
) VerifyError![]u8 {
    const detached: ?[]u8 = if (mimeBoundary(input) != null)
        try extractSignedContent(gpa, input)
    else
        null;
    defer if (detached) |content| gpa.free(content);

    const der = if (mimeBoundary(input) != null)
        try extractSignatureDer(gpa, input)
    else
        try decodePkcs7(gpa, input);
    defer gpa.free(der);

    const parsed = try parseSignedData(gpa, der);
    defer gpa.free(parsed.signed_attrs);

    const content = parsed.content orelse detached orelse
        return error.InvalidSignedDocument;
    if (parsed.message_digest.len != 32) return error.InvalidSignedDocument;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    if (!std.crypto.timing_safe.eql([32]u8, digest, parsed.message_digest[0..32].*))
        return error.DigestMismatch;

    const certificate = certmod.Certificate.parseDer(trusted_ca_der) catch
        return error.InvalidCertificate;
    switch (certificate.publicKey() catch return error.UnsupportedKeyAlgorithm) {
        .rsa_2048 => |key| {
            if (parsed.signature_algorithm != .rsa_pkcs1v15_sha256)
                return error.UnsupportedAlgorithm;
            var prepared = vail.crypto.rsa.PreparedPublicKey.init(key.exponent, key.modulus) catch
                return error.UnsupportedKeyAlgorithm;
            prepared.verifyPkcs1v15Sha256(&.{parsed.signed_attrs}, parsed.signature) catch
                return error.SignatureMismatch;
        },
        .ec_prime256v1 => |key| {
            if (parsed.signature_algorithm != .ecdsa_p256_sha256)
                return error.UnsupportedAlgorithm;
            const signature = try ecdsaSignatureFromDer(parsed.signature);
            const public_key = std.crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey.fromSec1(&key.bytes) catch
                return error.UnsupportedKeyAlgorithm;
            vail.crypto.p256.verify(
                std.crypto.hash.sha2.Sha256,
                parsed.signed_attrs,
                signature,
                public_key,
            ) catch return error.SignatureMismatch;
        },
    }
    return gpa.dupe(u8, content);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const test_permissions_p7s = @embedFile("testdata/test_permissions.p7s");
const test_ca_der = @embedFile("testdata/test_ca.der");
const test_leaf_der = @embedFile("testdata/test_rsa_leaf.der");
const test_ec_ca_der = @embedFile("testdata/test_ec_ca.der");
const test_permissions_ec_p7s = @embedFile("testdata/test_permissions_ec.p7s");

test "signed document: verifies a clear-signed S/MIME document" {
    const xml = try verifySignedDocument(testing.allocator, test_permissions_p7s, test_ca_der);
    defer testing.allocator.free(xml);
    try testing.expect(std.mem.indexOf(u8, xml, "<permissions>") != null);
    try testing.expect(std.mem.indexOf(u8, xml, "ddsz/*") != null);
}

test "signed document: verifies an ECDSA P-256 signature" {
    const xml = try verifySignedDocument(testing.allocator, test_permissions_ec_p7s, test_ec_ca_der);
    defer testing.allocator.free(xml);
    try testing.expect(std.mem.indexOf(u8, xml, "ec/*") != null);
}

test "signed document: rejects tampered content" {
    const tampered = try testing.allocator.dupe(u8, test_permissions_p7s);
    defer testing.allocator.free(tampered);
    const index = std.mem.indexOf(u8, tampered, "test_grant").?;
    tampered[index] = 'T';
    try testing.expectError(
        error.DigestMismatch,
        verifySignedDocument(testing.allocator, tampered, test_ca_der),
    );
}

test "signed document: rejects signatures from an untrusted CA" {
    try testing.expectError(
        error.SignatureMismatch,
        verifySignedDocument(testing.allocator, test_permissions_p7s, test_leaf_der),
    );
}

test "signed document: rejects unsigned input" {
    try testing.expectError(
        error.InvalidSignedDocument,
        verifySignedDocument(testing.allocator, "<dds></dds>", test_ca_der),
    );
}

test "fuzz: random signed documents do not panic" {
    var prng = std.Random.DefaultPrng.init(0x736d696d);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    var iter: usize = 0;
    while (iter < 1000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        if (verifySignedDocument(testing.allocator, buf[0..len], test_ca_der)) |content| {
            testing.allocator.free(content);
        } else |_| {}
    }
}
