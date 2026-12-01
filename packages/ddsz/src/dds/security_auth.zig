//! DDS-Security PKI-DH authentication handshake state machine.
//!
//! Implements the three-message handshake of the builtin authentication
//! plugin (DDS-Security 1.1 §9.5.2.3) on top of the token, certificate, ECDH
//! and key-exchange modules:
//!
//!   initiator                          replier
//!   beginRequest  ── request ──▶  beginReply
//!   processReply  ◀── reply ───
//!        └──────── final ───────▶  processFinal
//!
//! Both sides validate the peer certificate against the trusted CA, verify
//! the RSA-PSS signatures, perform ECDH prime256v1 key agreement and derive
//! the participant-to-participant key exchange material.

const std = @import("std");
const vail = @import("vail");
const exchange = @import("security_exchange.zig");
const handshake = @import("security_handshake.zig");
const certmod = @import("security_cert.zig");
const kex = @import("security_kex.zig");
const keyexchange = @import("security_keyexchange.zig");
const security_permissions = @import("security_permissions.zig");

pub const Error = handshake.Error || certmod.Error || kex.Error || keyexchange.Error || error{
    InvalidState,
    InvalidTokenClass,
    InvalidParticipantData,
    InvalidPrivateKey,
    AlgorithmMismatch,
    UnsupportedSignatureAlgorithm,
    InvalidPermissions,
    InvalidCrl,
    CrlNotYetValid,
    CrlExpired,
    InvalidOcsp,
    CertificateRevoked,
};

pub const Role = enum { initiator, replier };

pub const State = enum { init, request_sent, reply_sent, complete };

pub const Config = struct {
    /// Local identity certificate (DER) and private key (PKCS#8/PKCS#1 DER).
    certificate_der: []const u8,
    /// Optional PEM form used in the handshake `c.id` property. When empty it
    /// is generated from `certificate_der`.
    certificate_pem: []const u8 = "",
    private_key_der: []const u8,
    /// Serialized ParticipantBuiltinTopicData advertised as `c.pdata`.
    participant_data: []const u8,
    permissions: []const u8 = "",
    /// Trusted CA certificate (DER) used to validate the peer.
    trusted_ca_der: []const u8,
    /// CA that signs permissions documents; defaults to `trusted_ca_der`.
    permissions_ca_der: []const u8 = "",
    /// X.509 certificate revocation list (DER) signed by the trusted CA.
    /// When set, revoked local and peer identity certificates are rejected.
    crl_der: []const u8 = "",
    /// DER OCSPResponse covering the expected peer certificate. When set,
    /// the peer must be reported good; revoked or unknown certificates are
    /// rejected.
    ocsp_der: []const u8 = "",
    /// Expected peer participant GUID (checked against the peer's c.pdata).
    remote_guid: exchange.Guid,
    /// Current wall-clock time in seconds for certificate validity checks.
    now_seconds: i64,
    dsign_algo: []const u8 = handshake.dsign_rsa_pss_sha256,
    kagree_algo: []const u8 = handshake.kagree_ecdh_prime256v1,
};

pub const Handshake = struct {
    arena: std.heap.ArenaAllocator,
    role: Role,
    state: State = .init,

    local_certificate: certmod.Certificate,
    /// PEM form carried in `c.id` (CycloneDDS sends PEM, not DER).
    local_certificate_pem: []const u8,
    local_private_key: vail.crypto.rsa.PrivateKey,
    trusted_ca: certmod.Certificate,
    /// Verified CRL for the trusted CA; null when none was configured.
    crl: ?vail.x509.crl.List = null,
    /// Configured peer OCSP response; empty when none was configured.
    ocsp_der: []const u8 = "",
    permissions_ca_der: []const u8,
    local_participant_data: []const u8,
    local_permissions: []const u8,
    dsign_algo: []const u8,
    kagree_algo: []const u8,
    remote_guid: exchange.Guid,
    now_seconds: i64,

    ephemeral: kex.KeyPair,
    local_challenge: [handshake.challenge_size]u8,
    remote_challenge: [handshake.challenge_size]u8 = [_]u8{0} ** handshake.challenge_size,
    remote_dh: ?kex.PublicKey = null,
    remote_certificate: ?certmod.Certificate = null,
    hash_c1: [handshake.hash_size]u8 = [_]u8{0} ** handshake.hash_size,
    hash_c2: [handshake.hash_size]u8 = [_]u8{0} ** handshake.hash_size,
    shared_secret: [kex.shared_secret_size]u8 = [_]u8{0} ** kex.shared_secret_size,
    kx_material: ?keyexchange.KeyExchangeMaterial = null,
    /// Verified XML permissions document received from the peer (arena
    /// owned). Null when the peer did not send one.
    remote_permissions_xml: ?[]u8 = null,

    pub fn init(
        gpa: std.mem.Allocator,
        role: Role,
        config: Config,
        random: std.Random,
    ) Error!Handshake {
        if (!std.mem.eql(u8, config.dsign_algo, handshake.dsign_rsa_pss_sha256))
            return error.UnsupportedSignatureAlgorithm;
        if (!std.mem.eql(u8, config.kagree_algo, handshake.kagree_ecdh_prime256v1))
            return error.AlgorithmMismatch;

        const local_certificate = try certmod.Certificate.parseDer(config.certificate_der);
        const trusted_ca = try certmod.Certificate.parseDer(config.trusted_ca_der);
        const private_key = vail.crypto.rsa.PrivateKey.fromDer(config.private_key_der) catch
            return error.InvalidPrivateKey;

        // A configured CRL must be signed by the trusted CA and current; a
        // revoked local identity is refused before any handshake starts.
        var crl: ?vail.x509.crl.List = null;
        if (config.crl_der.len != 0) {
            crl = vail.x509.crl.parseAndVerify(
                config.crl_der,
                config.trusted_ca_der,
                config.now_seconds,
            ) catch |err| switch (err) {
                error.CrlNotYetValid => return error.CrlNotYetValid,
                error.CrlExpired => return error.CrlExpired,
                else => return error.InvalidCrl,
            };
            if (crl.?.isRevoked(config.certificate_der) catch return error.InvalidCrl)
                return error.CertificateRevoked;
        }

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const certificate_pem = if (config.certificate_pem.len != 0)
            config.certificate_pem
        else
            try certmod.derToPem(arena.allocator(), config.certificate_der);

        var ephemeral = try kex.KeyPair.generate(random);
        errdefer ephemeral.deinit();
        var challenge: [handshake.challenge_size]u8 = undefined;
        random.bytes(&challenge);

        return .{
            .arena = arena,
            .role = role,
            .local_certificate = local_certificate,
            .local_certificate_pem = certificate_pem,
            .local_private_key = private_key,
            .trusted_ca = trusted_ca,
            .crl = crl,
            .ocsp_der = config.ocsp_der,
            .permissions_ca_der = if (config.permissions_ca_der.len != 0)
                config.permissions_ca_der
            else
                config.trusted_ca_der,
            .local_participant_data = config.participant_data,
            .local_permissions = config.permissions,
            .dsign_algo = config.dsign_algo,
            .kagree_algo = config.kagree_algo,
            .remote_guid = config.remote_guid,
            .now_seconds = config.now_seconds,
            .ephemeral = ephemeral,
            .local_challenge = challenge,
        };
    }

    pub fn deinit(self: *Handshake) void {
        self.ephemeral.deinit();
        std.crypto.secureZero(u8, &self.local_challenge);
        std.crypto.secureZero(u8, &self.shared_secret);
        self.arena.deinit();
    }

    fn baseProperties(self: *const Handshake) [5]exchange.BinaryProperty {
        return .{
            .{ .name = handshake.prop_c_id, .value = self.local_certificate_pem },
            .{ .name = handshake.prop_c_perm, .value = self.local_permissions },
            .{ .name = handshake.prop_c_pdata, .value = self.local_participant_data },
            .{ .name = handshake.prop_c_dsign_algo, .value = self.dsign_algo },
            .{ .name = handshake.prop_c_kagree_algo, .value = self.kagree_algo },
        };
    }

    fn hashBaseProperties(self: *Handshake) Error![handshake.hash_size]u8 {
        const properties = self.baseProperties();
        return handshake.hashProperties(self.arena.allocator(), &properties);
    }

    fn sign(self: *Handshake, payload: []const u8, random: std.Random, out: []u8) Error![]const u8 {
        var salt: [32]u8 = undefined;
        random.bytes(&salt);
        const length = self.local_private_key.signPssSha256(payload, &salt, out) catch
            return error.InvalidSignature;
        return out[0..length];
    }

    /// Parse and validate the five identity properties of a request/reply
    /// token, including the certificate chain and participant data GUID.
    fn validateIdentity(
        self: *Handshake,
        token: exchange.DataHolder,
        expected_class_id: []const u8,
    ) Error!struct {
        certificate: certmod.Certificate,
        hash: [handshake.hash_size]u8,
    } {
        if (!std.mem.eql(u8, token.class_id, expected_class_id)) return error.InvalidTokenClass;

        const certificate_der = exchange.findBinaryProperty(token, handshake.prop_c_id) orelse
            return error.MissingProperty;
        const certificate = try certmod.parseAny(self.arena.allocator(), certificate_der);
        try certificate.verifyChain(&self.trusted_ca, self.now_seconds);
        if (self.crl) |list| {
            if (list.isRevoked(certificate.der) catch return error.InvalidCrl)
                return error.CertificateRevoked;
        }
        if (self.ocsp_der.len != 0) {
            const ocsp_status = vail.x509.ocsp.verify(
                self.ocsp_der,
                certificate.der,
                self.trusted_ca.der,
                self.now_seconds,
                .{},
            ) catch return error.InvalidOcsp;
            switch (ocsp_status) {
                .good => {},
                .revoked => return error.CertificateRevoked,
                .unknown => return error.InvalidOcsp,
            }
        }

        const dsign = exchange.findBinaryProperty(token, handshake.prop_c_dsign_algo) orelse
            return error.MissingProperty;
        if (!std.mem.eql(u8, handshake.propertyString(dsign), self.dsign_algo)) return error.AlgorithmMismatch;
        const kagree = exchange.findBinaryProperty(token, handshake.prop_c_kagree_algo) orelse
            return error.MissingProperty;
        if (!std.mem.eql(u8, handshake.propertyString(kagree), self.kagree_algo)) return error.AlgorithmMismatch;

        const participant_data = exchange.findBinaryProperty(token, handshake.prop_c_pdata) orelse
            return error.MissingProperty;
        try self.validateParticipantData(participant_data);

        const permissions_raw = exchange.findBinaryProperty(token, handshake.prop_c_perm) orelse
            return error.MissingProperty;

        // hash over the five identity properties in their canonical order.
        const properties = [_]exchange.BinaryProperty{
            .{ .name = handshake.prop_c_id, .value = certificate_der },
            .{ .name = handshake.prop_c_perm, .value = permissions_raw },
            .{ .name = handshake.prop_c_pdata, .value = participant_data },
            .{ .name = handshake.prop_c_dsign_algo, .value = dsign },
            .{ .name = handshake.prop_c_kagree_algo, .value = kagree },
        };
        const hash = try handshake.hashProperties(self.arena.allocator(), &properties);

        // Access control: a peer that advertises a permissions document must
        // prove it was signed by the permissions CA and belongs to the
        // certificate presented in the same token. CycloneDDS encodes empty
        // string properties as a single NUL byte.
        const has_permissions = std.mem.trim(u8, permissions_raw, "\x00 \t\r\n").len != 0;
        if (has_permissions) {
            const xml = security_permissions.verifySignedDocument(
                self.arena.allocator(),
                permissions_raw,
                self.permissions_ca_der,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidPermissions,
            };
            const remote_permissions = security_permissions.parse(self.arena.allocator(), xml) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidPermissions,
            };
            const certificate_subject = certificate.subjectNameAlloc(self.arena.allocator()) catch
                return error.InvalidPermissions;
            if (!subjectMatches(certificate_subject, remote_permissions.subject))
                return error.InvalidPermissions;
            if (!remote_permissions.validAt(self.now_seconds))
                return error.InvalidPermissions;
            self.remote_permissions_xml = xml;
        }

        // Cache the peer certificate and participant data for later steps.
        const cert_copy = try self.arena.allocator().dupe(u8, certificate_der);
        const cert_parsed = try certmod.parseAny(self.arena.allocator(), cert_copy);
        self.remote_certificate = cert_parsed;

        return .{ .certificate = cert_parsed, .hash = hash };
    }

    fn validateParticipantData(self: *Handshake, bytes: []const u8) Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.arena.allocator());
        defer arena_state.deinit();
        const data = exchange.decodeParticipantBuiltinTopicData(arena_state.allocator(), bytes) catch
            return error.InvalidParticipantData;
        const prefix = self.remote_guid.prefix;
        const expected = [3]u32{
            std.mem.readInt(u32, prefix[0..4], .big),
            std.mem.readInt(u32, prefix[4..8], .big),
            std.mem.readInt(u32, prefix[8..12], .big),
        };
        if (!std.mem.eql(u32, &data.key, &expected)) return error.InvalidParticipantData;
    }

    /// Compare a permissions `subject_name` with the certificate subject.
    /// RFC 2253 renders RDNs in reverse order and implementations differ on
    /// separators, so components are compared as an unordered set.
    fn subjectMatches(certificate_subject: []const u8, permissions_subject: []const u8) bool {
        if (permissions_subject.len == 0) return false;
        var total: usize = 0;
        var matched: usize = 0;
        var permissions_components = std.mem.splitScalar(u8, permissions_subject, ',');
        while (permissions_components.next()) |raw| {
            const component = std.mem.trim(u8, raw, " \t\r\n");
            if (component.len == 0) continue;
            total += 1;
            var certificate_components = std.mem.splitScalar(u8, certificate_subject, ',');
            while (certificate_components.next()) |certificate_raw| {
                const certificate_component = std.mem.trim(u8, certificate_raw, " \t\r\n");
                if (std.mem.eql(u8, certificate_component, component)) {
                    matched += 1;
                    break;
                }
            }
        }
        return total != 0 and matched == total;
    }

    /// Verified permissions document received from the peer, or null.
    pub fn remotePermissions(self: *const Handshake) ?[]const u8 {
        return self.remote_permissions_xml;
    }

    fn remoteCertificate(self: *Handshake) Error!certmod.Certificate {
        return self.remote_certificate orelse error.InvalidState;
    }

    /// Initiator: build the request token and move to `request_sent`.
    pub fn beginRequest(
        self: *Handshake,
        arena: std.mem.Allocator,
    ) Error!exchange.DataHolder {
        if (self.role != .initiator or self.state != .init) return error.InvalidState;
        const token = try handshake.buildRequestToken(arena, .{
            .certificate = self.local_certificate_pem,
            .permissions = self.local_permissions,
            .participant_data = self.local_participant_data,
            .dsign_algo = self.dsign_algo,
            .kagree_algo = self.kagree_algo,
            .dh_public_key = &self.ephemeral.public.bytes,
            .challenge1 = &self.local_challenge,
        });
        self.hash_c1 = try self.hashBaseProperties();
        self.state = .request_sent;
        return token;
    }

    /// Replier: validate the request, build and sign the reply token.
    pub fn beginReply(
        self: *Handshake,
        arena: std.mem.Allocator,
        request: exchange.DataHolder,
        random: std.Random,
    ) Error!exchange.DataHolder {
        if (self.role != .replier or self.state != .init) return error.InvalidState;

        const validated = try self.validateIdentity(request, exchange.handshake_request_token_class_id);
        const request_hash = exchange.findBinaryProperty(request, handshake.prop_hash_c1) orelse
            return error.MissingProperty;
        if (request_hash.len != handshake.hash_size or
            !std.crypto.timing_safe.eql([handshake.hash_size]u8, request_hash[0..handshake.hash_size].*, validated.hash))
            return error.InvalidHash;

        const challenge1 = exchange.findBinaryProperty(request, handshake.prop_challenge1) orelse
            return error.MissingProperty;
        if (challenge1.len != handshake.challenge_size) return error.InvalidChallenge;
        @memcpy(&self.remote_challenge, challenge1[0..handshake.challenge_size]);

        const dh1 = exchange.findBinaryProperty(request, handshake.prop_dh1) orelse
            return error.MissingProperty;
        self.remote_dh = try kex.PublicKey.fromSec1(dh1);

        self.hash_c1 = validated.hash;
        self.hash_c2 = try self.hashBaseProperties();

        const signature_buffer = try arena.alloc(u8, 256);
        const signature_payload = try handshake.replySignaturePayload(self.arena.allocator(), .{
            .hash_c1 = &self.hash_c1,
            .challenge1 = &self.remote_challenge,
            .dh1 = &self.remote_dh.?.bytes,
            .hash_c2 = &self.hash_c2,
            .challenge2 = &self.local_challenge,
            .dh2 = &self.ephemeral.public.bytes,
        });
        const signature = try self.sign(signature_payload, random, signature_buffer);

        const reply = try handshake.buildReplyToken(arena, .{
            .certificate = self.local_certificate_pem,
            .permissions = self.local_permissions,
            .participant_data = self.local_participant_data,
            .dsign_algo = self.dsign_algo,
            .kagree_algo = self.kagree_algo,
            .challenge1 = &self.remote_challenge,
            .dh1 = &self.remote_dh.?.bytes,
            .hash_c1 = &self.hash_c1,
            .challenge2 = &self.local_challenge,
            .dh2 = &self.ephemeral.public.bytes,
            .signature = signature,
        });
        self.state = .reply_sent;
        return reply;
    }

    /// Initiator: validate the reply, derive the shared secret and build the
    /// final token.
    pub fn processReply(
        self: *Handshake,
        arena: std.mem.Allocator,
        reply: exchange.DataHolder,
        random: std.Random,
    ) Error!exchange.DataHolder {
        if (self.role != .initiator or self.state != .request_sent) return error.InvalidState;

        const validated = try self.validateIdentity(reply, exchange.handshake_reply_token_class_id);

        const hash_c1 = exchange.findBinaryProperty(reply, handshake.prop_hash_c1);
        if (hash_c1) |value| {
            if (value.len != handshake.hash_size or
                !std.crypto.timing_safe.eql([handshake.hash_size]u8, value[0..handshake.hash_size].*, self.hash_c1))
                return error.InvalidHash;
        }
        const hash_c2 = exchange.findBinaryProperty(reply, handshake.prop_hash_c2);
        if (hash_c2) |value| {
            if (value.len != handshake.hash_size or
                !std.crypto.timing_safe.eql([handshake.hash_size]u8, value[0..handshake.hash_size].*, validated.hash))
                return error.InvalidHash;
        }
        self.hash_c2 = validated.hash;

        const challenge1 = exchange.findBinaryProperty(reply, handshake.prop_challenge1) orelse
            return error.MissingProperty;
        if (challenge1.len != handshake.challenge_size or
            !std.mem.eql(u8, challenge1, &self.local_challenge))
            return error.InvalidChallenge;
        const challenge2 = exchange.findBinaryProperty(reply, handshake.prop_challenge2) orelse
            return error.MissingProperty;
        if (challenge2.len != handshake.challenge_size) return error.InvalidChallenge;
        @memcpy(&self.remote_challenge, challenge2[0..handshake.challenge_size]);

        const dh1 = exchange.findBinaryProperty(reply, handshake.prop_dh1);
        if (dh1) |value| {
            if (!std.mem.eql(u8, value, &self.ephemeral.public.bytes)) return error.AlgorithmMismatch;
        }
        const dh2 = exchange.findBinaryProperty(reply, handshake.prop_dh2) orelse
            return error.MissingProperty;
        self.remote_dh = try kex.PublicKey.fromSec1(dh2);
        const reply_signature = exchange.findBinaryProperty(reply, handshake.prop_signature) orelse
            return error.MissingProperty;

        // Peers may omit the optional hash_c1/hash_c2/dh1 properties; the
        // signature still covers them, using the values we know locally.
        const fields = handshake.SignatureFields{
            .hash_c1 = hash_c1 orelse &self.hash_c1,
            .challenge1 = &self.local_challenge,
            .dh1 = dh1 orelse &self.ephemeral.public.bytes,
            .hash_c2 = hash_c2 orelse &self.hash_c2,
            .challenge2 = &self.remote_challenge,
            .dh2 = &self.remote_dh.?.bytes,
        };
        try certmod.verifyReplySignatureFields(
            self.arena.allocator(),
            &validated.certificate,
            fields,
            reply_signature,
            self.dsign_algo,
        );

        self.shared_secret = try self.ephemeral.sharedSecret(self.remote_dh.?);
        self.kx_material = keyexchange.deriveKeyExchangeMaterial(
            &self.shared_secret,
            &self.local_challenge,
            &self.remote_challenge,
        );

        const signature_buffer = try arena.alloc(u8, 256);
        const signature_payload = try handshake.finalSignaturePayload(self.arena.allocator(), .{
            .hash_c1 = &self.hash_c1,
            .challenge1 = &self.local_challenge,
            .dh1 = &self.ephemeral.public.bytes,
            .hash_c2 = &self.hash_c2,
            .challenge2 = &self.remote_challenge,
            .dh2 = &self.remote_dh.?.bytes,
        });
        const signature = try self.sign(signature_payload, random, signature_buffer);

        const final = try handshake.buildFinalToken(arena, .{
            .hash_c1 = &self.hash_c1,
            .challenge1 = &self.local_challenge,
            .dh1 = &self.ephemeral.public.bytes,
            .hash_c2 = &self.hash_c2,
            .challenge2 = &self.remote_challenge,
            .dh2 = &self.remote_dh.?.bytes,
            .signature = signature,
        });
        self.state = .complete;
        return final;
    }

    /// Replier: validate the final token, verify its signature and derive the
    /// shared secret.
    pub fn processFinal(self: *Handshake, final: exchange.DataHolder) Error!void {
        if (self.role != .replier or self.state != .reply_sent) return error.InvalidState;
        if (!std.mem.eql(u8, final.class_id, exchange.handshake_final_token_class_id))
            return error.InvalidTokenClass;

        const hash_c1 = exchange.findBinaryProperty(final, handshake.prop_hash_c1);
        if (hash_c1) |value| {
            if (value.len != handshake.hash_size or
                !std.crypto.timing_safe.eql([handshake.hash_size]u8, value[0..handshake.hash_size].*, self.hash_c1))
                return error.InvalidHash;
        }
        const hash_c2 = exchange.findBinaryProperty(final, handshake.prop_hash_c2);
        if (hash_c2) |value| {
            if (value.len != handshake.hash_size or
                !std.crypto.timing_safe.eql([handshake.hash_size]u8, value[0..handshake.hash_size].*, self.hash_c2))
                return error.InvalidHash;
        }

        const challenge1 = exchange.findBinaryProperty(final, handshake.prop_challenge1) orelse
            return error.MissingProperty;
        if (!std.mem.eql(u8, challenge1, &self.remote_challenge)) return error.InvalidChallenge;
        const challenge2 = exchange.findBinaryProperty(final, handshake.prop_challenge2) orelse
            return error.MissingProperty;
        if (!std.mem.eql(u8, challenge2, &self.local_challenge)) return error.InvalidChallenge;

        const dh1 = exchange.findBinaryProperty(final, handshake.prop_dh1);
        if (dh1) |value| {
            if (self.remote_dh == null or !std.mem.eql(u8, value, &self.remote_dh.?.bytes))
                return error.AlgorithmMismatch;
        }
        const dh2 = exchange.findBinaryProperty(final, handshake.prop_dh2);
        if (dh2) |value| {
            if (!std.mem.eql(u8, value, &self.ephemeral.public.bytes)) return error.AlgorithmMismatch;
        }
        const signature = exchange.findBinaryProperty(final, handshake.prop_signature) orelse
            return error.MissingProperty;

        const certificate = try self.remoteCertificate();
        const fields = handshake.SignatureFields{
            .hash_c1 = hash_c1 orelse &self.hash_c1,
            .challenge1 = &self.remote_challenge,
            .dh1 = dh1 orelse &self.remote_dh.?.bytes,
            .hash_c2 = hash_c2 orelse &self.hash_c2,
            .challenge2 = &self.local_challenge,
            .dh2 = dh2 orelse &self.ephemeral.public.bytes,
        };
        try certmod.verifyFinalSignatureFields(
            self.arena.allocator(),
            &certificate,
            fields,
            signature,
            self.dsign_algo,
        );

        self.shared_secret = try self.ephemeral.sharedSecret(self.remote_dh.?);
        self.kx_material = keyexchange.deriveKeyExchangeMaterial(
            &self.shared_secret,
            &self.remote_challenge,
            &self.local_challenge,
        );
        self.state = .complete;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const test_ca_der = @embedFile("testdata/test_ca.der");
const test_rsa_leaf_der = @embedFile("testdata/test_rsa_leaf.der");
const test_rsa_leaf_key = @embedFile("testdata/test_rsa_leaf.key.der");
const test_rsa_leaf2_der = @embedFile("testdata/test_rsa_leaf2.der");
const test_rsa_leaf2_key = @embedFile("testdata/test_rsa_leaf2.key.der");
const test_permissions_p7s = @embedFile("testdata/test_permissions.p7s");
const test_crl_ca_der = @embedFile("testdata/test_crl_ca.der");
const test_crl_der = @embedFile("testdata/test_crl.der");
const test_crl_leaf_der = @embedFile("testdata/test_crl_leaf.der");
const test_crl_leaf_key = @embedFile("testdata/test_crl_leaf.key.der");
const test_crl_leaf2_der = @embedFile("testdata/test_crl_leaf2.der");
const test_crl_leaf2_key = @embedFile("testdata/test_crl_leaf2.key.der");
const test_crl_revoked_der = @embedFile("testdata/test_crl_revoked.der");
const test_crl_revoked_key = @embedFile("testdata/test_crl_revoked.key.der");
const test_crl_expired_der = @embedFile("testdata/test_crl_expired.der");
const test_ocsp_good_der = @embedFile("testdata/test_ocsp_good.der");
const test_ocsp_revoked_der = @embedFile("testdata/test_ocsp_revoked.der");

const initiator_guid = exchange.Guid{
    .prefix = .{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c },
    .entity_id = 0x000001c1,
};
const replier_guid = exchange.Guid{
    .prefix = .{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c },
    .entity_id = 0x000001c1,
};
const test_now: i64 = 1_800_000_000;

fn sequenceBytes(comptime start: u8, comptime len: usize) [len]u8 {
    var out: [len]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = start +% @as(u8, @intCast(i));
    return out;
}

fn participantData(allocator: std.mem.Allocator, guid: exchange.Guid) ![]u8 {
    const data = exchange.ParticipantBuiltinTopicData{
        .key = .{
            std.mem.readInt(u32, guid.prefix[0..4], .big),
            std.mem.readInt(u32, guid.prefix[4..8], .big),
            std.mem.readInt(u32, guid.prefix[8..12], .big),
        },
        .identity_token = .{ .class_id = certmod.identity_token_class_id },
        .permissions_token = .{ .class_id = "DDS:Perm:1.0+Permissions" },
    };
    return exchange.encodeParticipantBuiltinTopicData(allocator, data);
}

fn configFor(
    certificate_der: []const u8,
    private_key_der: []const u8,
    participant_data: []const u8,
    remote_guid: exchange.Guid,
    trusted_ca_der: []const u8,
) Config {
    return .{
        .certificate_der = certificate_der,
        .private_key_der = private_key_der,
        .participant_data = participant_data,
        .trusted_ca_der = trusted_ca_der,
        .remote_guid = remote_guid,
        .now_seconds = test_now,
    };
}

test "security auth: full initiator/replier handshake" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(0x48414e44534841);
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_rsa_leaf_der, test_rsa_leaf_key, initiator_pdata, replier_guid, test_ca_der),
        prng.random(),
    );
    defer initiator.deinit();
    var replier = try Handshake.init(
        testing.allocator,
        .replier,
        configFor(test_rsa_leaf2_der, test_rsa_leaf2_key, replier_pdata, initiator_guid, test_ca_der),
        prng.random(),
    );
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Request -> reply, through the security wire format.
    const request = try initiator.beginRequest(arena);
    const request_wire = try exchange.encodeDataHolder(testing.allocator, request, .big);
    defer testing.allocator.free(request_wire);
    const request_rx = try exchange.decodeDataHolder(arena, request_wire, .big);
    const reply = try replier.beginReply(arena, request_rx, prng.random());

    const reply_wire = try exchange.encodeDataHolder(testing.allocator, reply, .big);
    defer testing.allocator.free(reply_wire);
    const reply_rx = try exchange.decodeDataHolder(arena, reply_wire, .big);
    const final = try initiator.processReply(arena, reply_rx, prng.random());

    const final_wire = try exchange.encodeDataHolder(testing.allocator, final, .big);
    defer testing.allocator.free(final_wire);
    const final_rx = try exchange.decodeDataHolder(arena, final_wire, .big);
    try replier.processFinal(final_rx);

    try testing.expectEqual(State.complete, initiator.state);
    try testing.expectEqual(State.complete, replier.state);
    try testing.expectEqualSlices(u8, &initiator.shared_secret, &replier.shared_secret);
    try testing.expect(initiator.kx_material != null);
    try testing.expect(replier.kx_material != null);
    try testing.expectEqualSlices(
        u8,
        &initiator.kx_material.?.master_salt,
        &replier.kx_material.?.master_salt,
    );
    try testing.expectEqualSlices(
        u8,
        &initiator.kx_material.?.master_sender_key,
        &replier.kx_material.?.master_sender_key,
    );
    // Shared secret must not be all zeros.
    try testing.expect(!std.mem.eql(u8, &initiator.shared_secret, &[_]u8{0} ** 32));
}

test "security auth: tampered request is rejected" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(7);
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_rsa_leaf_der, test_rsa_leaf_key, initiator_pdata, replier_guid, test_ca_der),
        prng.random(),
    );
    defer initiator.deinit();
    var replier = try Handshake.init(
        testing.allocator,
        .replier,
        configFor(test_rsa_leaf2_der, test_rsa_leaf2_key, replier_pdata, initiator_guid, test_ca_der),
        prng.random(),
    );
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request = try initiator.beginRequest(arena);
    // Corrupt hash_c1.
    const bad_properties = try arena.dupe(exchange.BinaryProperty, request.binary_properties);
    for (bad_properties) |*property| {
        if (std.mem.eql(u8, property.name, handshake.prop_hash_c1)) {
            const bad = try arena.dupe(u8, property.value);
            bad[0] ^= 0x01;
            property.value = bad;
        }
    }
    const bad_request = exchange.DataHolder{
        .class_id = request.class_id,
        .binary_properties = bad_properties,
    };
    try testing.expectError(error.InvalidHash, replier.beginReply(arena, bad_request, prng.random()));
}

test "security auth: untrusted certificate and wrong GUID are rejected" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(9);
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_rsa_leaf_der, test_rsa_leaf_key, initiator_pdata, replier_guid, test_ca_der),
        prng.random(),
    );
    defer initiator.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try initiator.beginRequest(arena);

    // Trusting the leaf itself as CA does not validate the chain.
    var wrong_ca = try Handshake.init(
        testing.allocator,
        .replier,
        configFor(test_rsa_leaf2_der, test_rsa_leaf2_key, replier_pdata, initiator_guid, test_rsa_leaf_der),
        prng.random(),
    );
    defer wrong_ca.deinit();
    try testing.expectError(error.InvalidCertificate, wrong_ca.beginReply(arena, request, prng.random()));

    // Expecting a different participant GUID rejects the c.pdata.
    var wrong_guid = try Handshake.init(
        testing.allocator,
        .replier,
        configFor(test_rsa_leaf2_der, test_rsa_leaf2_key, replier_pdata, replier_guid, test_ca_der),
        prng.random(),
    );
    defer wrong_guid.deinit();
    try testing.expectError(error.InvalidParticipantData, wrong_guid.beginReply(arena, request, prng.random()));
}

test "security auth: tampered reply signature is rejected" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(11);
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_rsa_leaf_der, test_rsa_leaf_key, initiator_pdata, replier_guid, test_ca_der),
        prng.random(),
    );
    defer initiator.deinit();
    var replier = try Handshake.init(
        testing.allocator,
        .replier,
        configFor(test_rsa_leaf2_der, test_rsa_leaf2_key, replier_pdata, initiator_guid, test_ca_der),
        prng.random(),
    );
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request = try initiator.beginRequest(arena);
    const reply = try replier.beginReply(arena, request, prng.random());
    const bad_properties = try arena.dupe(exchange.BinaryProperty, reply.binary_properties);
    for (bad_properties) |*property| {
        if (std.mem.eql(u8, property.name, handshake.prop_signature)) {
            const bad = try arena.dupe(u8, property.value);
            bad[0] ^= 0x01;
            property.value = bad;
        }
    }
    const bad_reply = exchange.DataHolder{
        .class_id = reply.class_id,
        .binary_properties = bad_properties,
    };
    try testing.expectError(error.InvalidSignature, initiator.processReply(arena, bad_reply, prng.random()));
}

test "security auth: permissions document must match the peer certificate" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(0x5045524d);
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_rsa_leaf_der, test_rsa_leaf_key, initiator_pdata, replier_guid, test_ca_der),
        prng.random(),
    );
    defer initiator.deinit();
    var replier_config = configFor(test_rsa_leaf2_der, test_rsa_leaf2_key, replier_pdata, initiator_guid, test_ca_der);
    // Signed by the trusted CA, but issued to the other leaf certificate.
    replier_config.permissions = test_permissions_p7s;
    var replier = try Handshake.init(testing.allocator, .replier, replier_config, prng.random());
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request = try initiator.beginRequest(arena);
    const reply = try replier.beginReply(arena, request, prng.random());
    try testing.expectError(
        error.InvalidPermissions,
        initiator.processReply(arena, reply, prng.random()),
    );
}

test "security auth: Cyclone-style reply without optional properties verifies" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(0x4359434c4f4e45);
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_rsa_leaf_der, test_rsa_leaf_key, initiator_pdata, replier_guid, test_ca_der),
        prng.random(),
    );
    defer initiator.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try initiator.beginRequest(arena);

    // Replier identity, sent with PEM c.id and NUL-terminated string values
    // exactly as CycloneDDS encodes them.
    const replier_key = try vail.crypto.rsa.PrivateKey.fromDer(test_rsa_leaf2_key);
    const replier_pem = try certmod.derToPem(arena, test_rsa_leaf2_der);
    const replier_identity = try participantData(arena, replier_guid);
    const dsign = "RSASSA-PSS-SHA256\x00";
    const kagree = "ECDH+prime256v1-CEUM\x00";
    const base = [_]exchange.BinaryProperty{
        .{ .name = handshake.prop_c_id, .value = replier_pem },
        .{ .name = handshake.prop_c_perm, .value = &[_]u8{0} },
        .{ .name = handshake.prop_c_pdata, .value = replier_identity },
        .{ .name = handshake.prop_c_dsign_algo, .value = dsign },
        .{ .name = handshake.prop_c_kagree_algo, .value = kagree },
    };
    const hash_c2 = try handshake.hashProperties(arena, &base);

    const challenge1 = initiator.local_challenge;
    const dh1 = initiator.ephemeral.public.bytes;
    const challenge2 = sequenceBytes(0x20, handshake.challenge_size);
    var replier_ephemeral = try kex.KeyPair.generate(prng.random());
    defer replier_ephemeral.deinit();
    const dh2 = replier_ephemeral.public.bytes;

    const fields = handshake.SignatureFields{
        .hash_c1 = &initiator.hash_c1,
        .challenge1 = &challenge1,
        .dh1 = &dh1,
        .hash_c2 = &hash_c2,
        .challenge2 = &challenge2,
        .dh2 = &dh2,
    };
    const payload = try handshake.replySignaturePayload(arena, fields);
    var signature: [256]u8 = undefined;
    const signature_len = try replier_key.signPssSha256(payload, &sequenceBytes(0x44, 32), &signature);

    // CycloneDDS with IncludeOptionalFields=false omits hash_c1, hash_c2 and
    // dh1 from the reply token; the signature still covers them.
    const properties = [_]exchange.BinaryProperty{
        base[0],                                        base[1],                                                      base[2],                                                      base[3],                                                                     base[4],
        .{ .name = handshake.prop_dh2, .value = &dh2 }, .{ .name = handshake.prop_challenge1, .value = &challenge1 }, .{ .name = handshake.prop_challenge2, .value = &challenge2 }, .{ .name = handshake.prop_signature, .value = signature[0..signature_len] },
    };
    const reply = exchange.DataHolder{
        .class_id = exchange.handshake_reply_token_class_id,
        .binary_properties = &properties,
    };

    const final = try initiator.processReply(arena, reply, prng.random());
    _ = final;
    try testing.expectEqual(State.complete, initiator.state);
    try testing.expect(!std.mem.eql(u8, &initiator.shared_secret, &[_]u8{0} ** 32));
}

test "security auth: CRL rejects a revoked local certificate" {
    const pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(pdata);

    var prng = std.Random.DefaultPrng.init(13);
    var config = configFor(test_crl_revoked_der, test_crl_revoked_key, pdata, replier_guid, test_crl_ca_der);
    config.crl_der = test_crl_der;
    try testing.expectError(
        error.CertificateRevoked,
        Handshake.init(testing.allocator, .initiator, config, prng.random()),
    );
}

test "security auth: CRL rejects a revoked peer certificate" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(15);
    // The revoked participant does not check its own certificate, so the
    // rejection has to come from the peer's CRL.
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_crl_revoked_der, test_crl_revoked_key, initiator_pdata, replier_guid, test_crl_ca_der),
        prng.random(),
    );
    defer initiator.deinit();

    var replier_config = configFor(test_crl_leaf2_der, test_crl_leaf2_key, replier_pdata, initiator_guid, test_crl_ca_der);
    replier_config.crl_der = test_crl_der;
    var replier = try Handshake.init(testing.allocator, .replier, replier_config, prng.random());
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try initiator.beginRequest(arena);
    try testing.expectError(error.CertificateRevoked, replier.beginReply(arena, request, prng.random()));
}

test "security auth: CRL allows non-revoked certificates" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(19);
    var initiator_config = configFor(test_crl_leaf_der, test_crl_leaf_key, initiator_pdata, replier_guid, test_crl_ca_der);
    initiator_config.crl_der = test_crl_der;
    var initiator = try Handshake.init(testing.allocator, .initiator, initiator_config, prng.random());
    defer initiator.deinit();

    var replier_config = configFor(test_crl_leaf2_der, test_crl_leaf2_key, replier_pdata, initiator_guid, test_crl_ca_der);
    replier_config.crl_der = test_crl_der;
    var replier = try Handshake.init(testing.allocator, .replier, replier_config, prng.random());
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try initiator.beginRequest(arena);
    const reply = try replier.beginReply(arena, request, prng.random());
    _ = reply;
    try testing.expectEqual(State.reply_sent, replier.state);
}

test "security auth: expired or foreign CRL is rejected" {
    const pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(pdata);

    var prng = std.Random.DefaultPrng.init(21);
    var expired = configFor(test_crl_leaf_der, test_crl_leaf_key, pdata, replier_guid, test_crl_ca_der);
    expired.crl_der = test_crl_expired_der;
    try testing.expectError(
        error.CrlExpired,
        Handshake.init(testing.allocator, .initiator, expired, prng.random()),
    );

    // A CRL signed by a CA other than the configured trust anchor.
    var foreign = configFor(test_crl_leaf_der, test_crl_leaf_key, pdata, replier_guid, test_ca_der);
    foreign.crl_der = test_crl_der;
    try testing.expectError(
        error.InvalidCrl,
        Handshake.init(testing.allocator, .initiator, foreign, prng.random()),
    );
}

test "security auth: OCSP accepts a good peer certificate" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(23);
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_crl_leaf_der, test_crl_leaf_key, initiator_pdata, replier_guid, test_crl_ca_der),
        prng.random(),
    );
    defer initiator.deinit();

    var replier_config = configFor(test_crl_leaf2_der, test_crl_leaf2_key, replier_pdata, initiator_guid, test_crl_ca_der);
    replier_config.ocsp_der = test_ocsp_good_der;
    var replier = try Handshake.init(testing.allocator, .replier, replier_config, prng.random());
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try initiator.beginRequest(arena);
    const reply = try replier.beginReply(arena, request, prng.random());
    _ = reply;
    try testing.expectEqual(State.reply_sent, replier.state);
}

test "security auth: OCSP rejects a revoked peer certificate" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(25);
    // The revoked participant does not check its own certificate.
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_crl_revoked_der, test_crl_revoked_key, initiator_pdata, replier_guid, test_crl_ca_der),
        prng.random(),
    );
    defer initiator.deinit();

    var replier_config = configFor(test_crl_leaf2_der, test_crl_leaf2_key, replier_pdata, initiator_guid, test_crl_ca_der);
    replier_config.ocsp_der = test_ocsp_revoked_der;
    var replier = try Handshake.init(testing.allocator, .replier, replier_config, prng.random());
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try initiator.beginRequest(arena);
    try testing.expectError(error.CertificateRevoked, replier.beginReply(arena, request, prng.random()));
}

test "security auth: OCSP rejects a certificate the response does not cover" {
    const initiator_pdata = try participantData(testing.allocator, initiator_guid);
    defer testing.allocator.free(initiator_pdata);
    const replier_pdata = try participantData(testing.allocator, replier_guid);
    defer testing.allocator.free(replier_pdata);

    var prng = std.Random.DefaultPrng.init(27);
    // The configured response is for test_crl_leaf, not test_crl_leaf2.
    var initiator = try Handshake.init(
        testing.allocator,
        .initiator,
        configFor(test_crl_leaf2_der, test_crl_leaf2_key, initiator_pdata, replier_guid, test_crl_ca_der),
        prng.random(),
    );
    defer initiator.deinit();

    var replier_config = configFor(test_crl_leaf_der, test_crl_leaf_key, replier_pdata, initiator_guid, test_crl_ca_der);
    replier_config.ocsp_der = test_ocsp_good_der;
    var replier = try Handshake.init(testing.allocator, .replier, replier_config, prng.random());
    defer replier.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try initiator.beginRequest(arena);
    try testing.expectError(error.InvalidOcsp, replier.beginReply(arena, request, prng.random()));
}
