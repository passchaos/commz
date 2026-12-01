//! Participant-level DDS-Security context.
//!
//! Owns the local identity material, advertises the SPDP identity token and
//! drives one authentication handshake per remote participant over the
//! builtin ParticipantStatelessMessage endpoint.
//!
//! The participant with the lexicographically smaller GUID prefix initiates;
//! the other side creates its replier handshake when the request arrives.
//! Handshake messages are `nn_participant_generic_message` payloads with the
//! `dds.sec.auth` class id, matching CycloneDDS/FastDDS.

const std = @import("std");
const vail = @import("vail");
const types = @import("../rtps/types.zig");
const exchange = @import("security_exchange.zig");
const handshake = @import("security_handshake.zig");
const certmod = @import("security_cert.zig");
const auth = @import("security_auth.zig");
const keyexchange = @import("security_keyexchange.zig");
const security_permissions = @import("security_permissions.zig");
const security_log = @import("security_log.zig");
const data_tags = @import("data_tags.zig");

pub const permissions_token_class_id = "DDS:Access:Permissions:1.0";

pub const Error = auth.Error || exchange.Error || certmod.Error || error{
    InvalidIdentityToken,
};

pub const Config = struct {
    certificate_der: []const u8,
    private_key_der: []const u8,
    /// DDS-Security governance XML; empty selects the default ENCRYPT policy.
    governance_xml: []const u8 = "",
    /// Local CA and the trust anchor for peers (usually the same file).
    ca_der: []const u8,
    trusted_ca_der: []const u8,
    /// CA that signs permissions documents; defaults to `trusted_ca_der`.
    permissions_ca_der: []const u8 = "",
    permissions: []const u8 = "",
    /// X.509 certificate revocation list (DER) signed by `trusted_ca_der`.
    /// When set, revoked local and peer identity certificates are rejected.
    crl_der: []const u8 = "",
    /// DER OCSPResponse covering the expected peer certificate.
    ocsp_der: []const u8 = "",
    /// Optional builtin logging plugin. Events are delivered synchronously on
    /// the calling thread.
    logging: ?security_log.Plugin = null,
};

/// A handshake message to send to a remote participant.
pub const Outbound = struct {
    destination: types.GuidPrefix,
    sn: i64,
    payload: []u8,

    pub fn deinit(self: *Outbound, gpa: std.mem.Allocator) void {
        gpa.free(self.payload);
    }
};

const Role = enum { initiator, replier };

const Peer = struct {
    prefix: types.GuidPrefix,
    role: Role,
    handshake: auth.Handshake,
    /// Parsed permissions document received during authentication, cached
    /// after the handshake completes.
    permissions: ?security_permissions.Permissions = null,
    permissions_loaded: bool = false,
    tx_sn: i64 = 0,
    last_rx_sn: i64 = 0,
    last_rx_guid: exchange.Guid = .{},
    /// Last handshake message payload (and its stateless DATA sequence
    /// number), retransmitted until the handshake completes.
    last_payload: []u8 = &.{},
    last_sn: i64 = 0,
    /// AuthRequest payload sent before the handshake request.
    auth_payload: []u8 = &.{},
    auth_sn: i64 = 0,
    last_tx_ns: i64 = 0,
    resend_attempts: u8 = 0,

    fn deinit(self: *Peer, gpa: std.mem.Allocator) void {
        if (self.last_payload.len != 0) gpa.free(self.last_payload);
        if (self.auth_payload.len != 0) gpa.free(self.auth_payload);
        if (self.permissions) |*permissions| permissions.deinit(gpa);
        self.handshake.deinit();
    }
};

const SpinLock = struct {
    next: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    serving: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn lock(self: *SpinLock) void {
        const ticket = self.next.fetchAdd(1, .monotonic);
        var spins: u32 = 0;
        while (self.serving.load(.acquire) != ticket) {
            spins += 1;
            if (spins < 64) {
                std.atomic.spinLoopHint();
            } else {
                _ = std.os.linux.sched_yield();
            }
        }
    }

    fn unlock(self: *SpinLock) void {
        _ = self.serving.fetchAdd(1, .release);
    }
};

fn osRandom() std.Random.DefaultPrng {
    var seed: [8]u8 = undefined;
    _ = std.os.linux.getrandom(&seed, seed.len, 0);
    return std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little));
}

fn nowSeconds() i64 {
    var ts: std.posix.timespec = undefined;
    if (std.posix.system.clock_gettime(std.posix.CLOCK.REALTIME, &ts) != 0) return 0;
    return @intCast(ts.sec);
}

fn participantKey(prefix: types.GuidPrefix) [3]u32 {
    return .{
        std.mem.readInt(u32, prefix.bytes[0..4], .big),
        std.mem.readInt(u32, prefix.bytes[4..8], .big),
        std.mem.readInt(u32, prefix.bytes[8..12], .big),
    };
}

fn participantGuid(prefix: types.GuidPrefix) exchange.Guid {
    return .{ .prefix = prefix.bytes, .entity_id = 0x000001c1 };
}

fn prefixLess(a: types.GuidPrefix, b: types.GuidPrefix) bool {
    return std.mem.order(u8, &a.bytes, &b.bytes) == .lt;
}

/// Derive the DDS-Security adjusted participant GUID prefix from an
/// identity certificate and a candidate prefix.
pub fn adjustedPrefix(
    gpa: std.mem.Allocator,
    certificate_der: []const u8,
    candidate: types.GuidPrefix,
) !types.GuidPrefix {
    const certificate = try certmod.Certificate.parseDer(certificate_der);
    const prefix = try certmod.adjustedGuidPrefix(gpa, &certificate, candidate.bytes);
    return .{ .bytes = prefix };
}

pub const Context = struct {
    gpa: std.mem.Allocator,
    local_prefix: types.GuidPrefix,
    config: Config,
    local_certificate: certmod.Certificate,
    local_participant_data: []u8,
    identity_token: []u8,
    permissions_token: []u8,
    peers: std.ArrayListUnmanaged(Peer) = .empty,
    outbox: std.ArrayListUnmanaged(Outbound) = .empty,
    next_sn: i64 = 1,
    mutex: SpinLock = .{},

    pub fn init(
        gpa: std.mem.Allocator,
        local_prefix: types.GuidPrefix,
        config: Config,
    ) !Context {
        var self = Context{
            .gpa = gpa,
            .local_prefix = local_prefix,
            .config = config,
            .local_certificate = try certmod.Certificate.parseDer(config.certificate_der),
            .local_participant_data = &.{},
            .identity_token = &.{},
            .permissions_token = &.{},
        };
        errdefer self.deinit();

        // Reject a revoked local identity before the participant starts.
        if (config.crl_der.len != 0) {
            const crl = vail.x509.crl.parseAndVerify(
                config.crl_der,
                config.trusted_ca_der,
                nowSeconds(),
            ) catch |err| switch (err) {
                error.CrlNotYetValid => return error.CrlNotYetValid,
                error.CrlExpired => return error.CrlExpired,
                else => return error.InvalidCrl,
            };
            if (crl.isRevoked(config.certificate_der) catch return error.InvalidCrl)
                return error.CertificateRevoked;
        }

        const pdata = exchange.ParticipantBuiltinTopicData{
            .key = participantKey(local_prefix),
            .identity_token = .{ .class_id = certmod.identity_token_class_id },
            .permissions_token = .{ .class_id = "DDS:Perm:1.0+Permissions" },
        };
        self.local_participant_data = try exchange.encodeParticipantBuiltinTopicData(gpa, pdata);

        const ca = try certmod.Certificate.parseDer(config.ca_der);
        self.identity_token = try certmod.encodeSpdpIdentityToken(gpa, &self.local_certificate, &ca, .little);
        self.permissions_token = try exchange.encodeDataHolder(
            gpa,
            .{ .class_id = permissions_token_class_id },
            .little,
        );
        return self;
    }

    pub fn deinit(self: *Context) void {
        for (self.peers.items) |*peer| peer.deinit(self.gpa);
        self.peers.deinit(self.gpa);
        for (self.outbox.items) |*out| out.deinit(self.gpa);
        self.outbox.deinit(self.gpa);
        if (self.local_participant_data.len != 0) self.gpa.free(self.local_participant_data);
        if (self.identity_token.len != 0) self.gpa.free(self.identity_token);
        if (self.permissions_token.len != 0) self.gpa.free(self.permissions_token);
    }

    pub fn identityToken(self: *const Context) []const u8 {
        return self.identity_token;
    }

    /// Serialized `DDS:Access:Permissions:1.0` DataHolder advertised in SPDP.
    pub fn permissionsToken(self: *const Context) []const u8 {
        return self.permissions_token;
    }

    fn findPeer(self: *Context, prefix: types.GuidPrefix) ?*Peer {
        for (self.peers.items) |*peer| {
            if (peer.prefix.eql(prefix)) return peer;
        }
        return null;
    }

    /// Emit a security log event through the configured plugin. The message is
    /// formatted into a stack buffer and borrowed by the sink call.
    fn logEvent(
        self: *Context,
        category: security_log.Category,
        severity: security_log.Severity,
        prefix: types.GuidPrefix,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        const plugin = &(self.config.logging orelse return);
        var buf: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, fmt, args) catch return;
        plugin.log(category, severity, prefix, message);
    }

    /// Report a local endpoint that the access-control plugin denied.
    pub fn logAccessDenied(self: *Context, topic: []const u8, op: security_permissions.Operation) void {
        self.logEvent(
            .access_control,
            .warning,
            self.local_prefix,
            "local {s} on topic '{s}' denied by permissions",
            .{ @tagName(op), topic },
        );
    }

    fn newHandshake(self: *Context, prefix: types.GuidPrefix, role: Role) !auth.Handshake {
        var prng = osRandom();
        return auth.Handshake.init(
            self.gpa,
            if (role == .initiator) .initiator else .replier,
            .{
                .certificate_der = self.config.certificate_der,
                .private_key_der = self.config.private_key_der,
                .participant_data = self.local_participant_data,
                .permissions = self.config.permissions,
                .trusted_ca_der = self.config.trusted_ca_der,
                .permissions_ca_der = self.config.permissions_ca_der,
                .crl_der = self.config.crl_der,
                .ocsp_der = self.config.ocsp_der,
                .remote_guid = participantGuid(prefix),
                .now_seconds = nowSeconds(),
            },
            prng.random(),
        );
    }

    fn createPeer(self: *Context, prefix: types.GuidPrefix, role: Role) !*Peer {
        const h = try self.newHandshake(prefix, role);
        try self.peers.append(self.gpa, .{
            .prefix = prefix,
            .role = role,
            .handshake = h,
        });
        return &self.peers.items[self.peers.items.len - 1];
    }

    fn buildMessage(
        self: *Context,
        arena: std.mem.Allocator,
        peer: *Peer,
        class_id: []const u8,
        token: exchange.DataHolder,
        related: ?exchange.MessageIdentity,
    ) ![]u8 {
        peer.tx_sn += 1;
        const holders = try arena.alloc(exchange.DataHolder, 1);
        holders[0] = token;
        const message = exchange.GenericMessage{
            .message_identity = .{
                .source_guid = .{
                    .prefix = self.local_prefix.bytes,
                    .entity_id = 0x000201c3,
                },
                .sequence_number = peer.tx_sn,
            },
            .related_message_identity = related orelse .{},
            .destination_participant_guid = participantGuid(peer.prefix),
            .message_class_id = class_id,
            .message_data = holders,
        };
        const raw = try exchange.encodeGenericMessage(self.gpa, message);
        defer self.gpa.free(raw);
        // The builtin stateless writer serializes with a CDR encapsulation
        // header (CycloneDDS pserop serdata) and pads the payload to 4 bytes.
        const padded = (raw.len + 3) & ~@as(usize, 3);
        const out = try self.gpa.alloc(u8, 4 + padded);
        out[0] = 0x00;
        out[1] = 0x01; // CDR_LE
        out[2] = 0x00;
        out[3] = 0x00;
        @memcpy(out[4..][0..raw.len], raw);
        @memset(out[4 + raw.len ..], 0);
        if (peer.last_payload.len != 0) self.gpa.free(peer.last_payload);
        peer.last_payload = self.gpa.dupe(u8, out) catch &.{};
        peer.last_sn = peer.tx_sn;
        peer.last_tx_ns = types.monotonicNanos();
        peer.resend_attempts = 0;
        return out;
    }

    fn storeAuthRequest(self: *Context, peer: *Peer, payload: []const u8) void {
        if (peer.auth_payload.len != 0) self.gpa.free(peer.auth_payload);
        peer.auth_payload = self.gpa.dupe(u8, payload) catch &.{};
        peer.auth_sn = peer.tx_sn;
    }

    fn rememberIncoming(peer: *Peer, message: exchange.GenericMessage) void {
        peer.last_rx_sn = message.message_identity.sequence_number;
        peer.last_rx_guid = message.message_identity.source_guid;
    }

    fn queue(self: *Context, destination: types.GuidPrefix, sn: i64, payload: []u8) !void {
        errdefer self.gpa.free(payload);
        try self.outbox.append(self.gpa, .{ .destination = destination, .sn = sn, .payload = payload });
    }

    /// Pop one pending message to send. The caller owns the payload.
    pub fn popOutbound(self: *Context) ?Outbound {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.outbox.items.len == 0) return null;
        return self.outbox.orderedRemove(0);
    }

    /// A remote participant with an identity token was discovered. Only the
    /// lower GUID prefix starts the handshake.
    pub fn onParticipantDiscovered(
        self: *Context,
        prefix: types.GuidPrefix,
        identity_token: []const u8,
    ) Error!void {
        if (prefix.eql(self.local_prefix) or identity_token.len == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.findPeer(prefix) != null) return;
        if (!prefixLess(self.local_prefix, prefix)) {
            // Replier: wait for the request; create the handshake lazily.
            return;
        }

        const peer = try self.createPeer(prefix, .initiator);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // CycloneDDS requires an AuthRequestMessageToken (future_challenge)
        // before the handshake request so the replier knows challenge1.
        const auth_request_props = try arena.alloc(exchange.BinaryProperty, 1);
        auth_request_props[0] = .{
            .name = handshake.prop_future_challenge,
            .value = &peer.handshake.local_challenge,
        };
        const auth_request_token = exchange.DataHolder{
            .class_id = exchange.auth_request_token_class_id,
            .binary_properties = auth_request_props,
        };
        const auth_request = try self.buildMessage(
            arena,
            peer,
            exchange.auth_request_message_class_id,
            auth_request_token,
            null,
        );
        self.storeAuthRequest(peer, auth_request);
        try self.queue(prefix, peer.tx_sn, auth_request);

        const request = try peer.handshake.beginRequest(arena);
        const payload = try self.buildMessage(arena, peer, exchange.auth_message_class_id, request, null);
        try self.queue(prefix, peer.tx_sn, payload);
        self.logEvent(.authentication, .informational, prefix, "authentication started", .{});
    }

    /// Handle a ParticipantStatelessMessage payload.
    pub fn onStatelessMessage(
        self: *Context,
        source_prefix: types.GuidPrefix,
        payload: []const u8,
    ) Error!void {
        if (source_prefix.eql(self.local_prefix)) return;
        self.mutex.lock();
        defer self.mutex.unlock();

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        if (payload.len < 4) return;
        const identifier = std.mem.readInt(u16, payload[0..2], .big);
        const endian: std.builtin.Endian = switch (identifier) {
            0x0000 => .big,
            0x0001 => .little,
            else => return,
        };
        const message = try exchange.decodeGenericMessage(arena, payload[4..], endian);
        if (!std.mem.eql(u8, message.message_class_id, exchange.auth_message_class_id))
            return;
        if (message.message_data.len == 0) return;
        const token = message.message_data[0];

        var peer = self.findPeer(source_prefix);
        if (peer == null) {
            if (!std.mem.eql(u8, token.class_id, exchange.handshake_request_token_class_id))
                return;
            peer = try self.createPeer(source_prefix, .replier);
        }
        const p = peer.?;
        rememberIncoming(p, message);
        const related = exchange.MessageIdentity{
            .source_guid = message.message_identity.source_guid,
            .sequence_number = message.message_identity.sequence_number,
        };

        if (std.mem.eql(u8, token.class_id, exchange.handshake_request_token_class_id) and
            p.role == .initiator and p.handshake.state == .request_sent)
        {
            // Simultaneous initiation: the higher GUID prefix yields and
            // becomes the replier (CycloneDDS resolves it the same way).
            if (prefixLess(self.local_prefix, p.prefix)) return;
            p.handshake.deinit();
            p.handshake = try self.newHandshake(p.prefix, .replier);
            p.role = .replier;
            if (p.permissions) |*permissions| permissions.deinit(self.gpa);
            p.permissions = null;
            p.permissions_loaded = false;
            p.tx_sn = 0;
            if (p.last_payload.len != 0) {
                self.gpa.free(p.last_payload);
                p.last_payload = &.{};
            }
            if (p.auth_payload.len != 0) {
                self.gpa.free(p.auth_payload);
                p.auth_payload = &.{};
            }
        }

        if (std.mem.eql(u8, token.class_id, exchange.handshake_request_token_class_id) and
            p.role == .replier and p.handshake.state == .init)
        {
            var prng = osRandom();
            const reply = p.handshake.beginReply(arena, token, prng.random()) catch |err| {
                self.logEvent(.authentication, .warning, source_prefix, "handshake reply failed: {s}", .{@errorName(err)});
                return err;
            };
            const out = try self.buildMessage(arena, p, exchange.auth_message_class_id, reply, related);
            try self.queue(p.prefix, p.tx_sn, out);
            return;
        }

        if (std.mem.eql(u8, token.class_id, exchange.handshake_reply_token_class_id) and
            p.role == .initiator and p.handshake.state == .request_sent)
        {
            var prng = osRandom();
            const final = p.handshake.processReply(arena, token, prng.random()) catch |err| {
                self.logEvent(.authentication, .warning, source_prefix, "reply processing failed: {s}", .{@errorName(err)});
                return err;
            };
            const out = try self.buildMessage(arena, p, exchange.auth_message_class_id, final, related);
            try self.queue(p.prefix, p.tx_sn, out);
            if (p.handshake.state == .complete) {
                self.logEvent(.authentication, .notice, source_prefix, "authentication complete", .{});
            }
            return;
        }

        if (std.mem.eql(u8, token.class_id, exchange.handshake_final_token_class_id) and
            p.role == .replier and p.handshake.state == .reply_sent)
        {
            p.handshake.processFinal(token) catch |err| {
                self.logEvent(.authentication, .warning, source_prefix, "final processing failed: {s}", .{@errorName(err)});
                return err;
            };
            if (p.handshake.state == .complete) {
                self.logEvent(.authentication, .notice, source_prefix, "authentication complete", .{});
            }
            return;
        }
    }

    /// Retransmit pending handshake messages until the handshake completes.
    /// Stateless discovery messages are best-effort; CycloneDDS may not have
    /// created its handshake FSM yet when the first request arrives.
    pub fn tick(self: *Context) void {
        const now = types.monotonicNanos();
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.peers.items) |*peer| {
            if (peer.handshake.state == .complete) continue;
            if (peer.last_payload.len == 0) continue;
            if (peer.resend_attempts >= 30) continue;
            if (peer.last_tx_ns != 0 and now - peer.last_tx_ns < std.time.ns_per_s) continue;
            peer.last_tx_ns = now;
            peer.resend_attempts += 1;
            if (peer.role == .initiator and peer.auth_payload.len != 0) {
                const auth_copy = self.gpa.dupe(u8, peer.auth_payload) catch continue;
                self.queue(peer.prefix, peer.auth_sn, auth_copy) catch continue;
            }
            const copy = self.gpa.dupe(u8, peer.last_payload) catch continue;
            self.queue(peer.prefix, peer.last_sn, copy) catch continue;
        }
    }

    pub fn dropPeer(self: *Context, prefix: types.GuidPrefix) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var i: usize = 0;
        while (i < self.peers.items.len) {
            if (self.peers.items[i].prefix.eql(prefix)) {
                var peer = self.peers.swapRemove(i);
                peer.deinit(self.gpa);
                return;
            }
            i += 1;
        }
    }

    pub fn isAuthenticated(self: *Context, prefix: types.GuidPrefix) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const peer = self.findPeer(prefix) orelse return false;
        return peer.handshake.state == .complete;
    }

    pub fn sharedSecret(self: *Context, prefix: types.GuidPrefix) ?[32]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const peer = self.findPeer(prefix) orelse return null;
        if (peer.handshake.state != .complete) return null;
        return peer.handshake.shared_secret;
    }

    pub fn keyExchangeMaterial(self: *Context, prefix: types.GuidPrefix) ?keyexchange.KeyExchangeMaterial {
        self.mutex.lock();
        defer self.mutex.unlock();
        const peer = self.findPeer(prefix) orelse return null;
        if (peer.handshake.state != .complete) return null;
        return peer.handshake.kx_material;
    }

    /// Access-control verdict for a remote participant. Returns null when the
    /// peer is unknown, not authenticated, or did not send a permissions
    /// document (interoperability default: allow). A malformed document fails
    /// closed.
    pub fn remoteAllows(
        self: *Context,
        prefix: types.GuidPrefix,
        domain: u32,
        topic: []const u8,
        partition: []const u8,
        endpoint_tags: []const data_tags.Tag,
        op: security_permissions.Operation,
    ) ?bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const peer = self.findPeer(prefix) orelse return null;
        if (peer.handshake.state != .complete) return null;
        if (!peer.permissions_loaded) {
            peer.permissions_loaded = true;
            if (peer.handshake.remotePermissions()) |xml| {
                peer.permissions = security_permissions.parse(self.gpa, xml) catch {
                    self.logEvent(.access_control, .warning, prefix, "peer permissions document rejected", .{});
                    return false;
                };
            }
        }
        if (peer.permissions) |*permissions| {
            if (!permissions.validAt(nowSeconds())) return false;
            return permissions.allowsPartitionTags(domain, topic, partition, endpoint_tags, op);
        }
        return null;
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

const prefix_a = types.GuidPrefix{ .bytes = .{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c } };
const prefix_b = types.GuidPrefix{ .bytes = .{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c } };

test "security participant: handshake over stateless messages" {
    var a = try Context.init(testing.allocator, prefix_a, .{
        .certificate_der = test_rsa_leaf_der,
        .private_key_der = test_rsa_leaf_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
    });
    defer a.deinit();
    var b = try Context.init(testing.allocator, prefix_b, .{
        .certificate_der = test_rsa_leaf2_der,
        .private_key_der = test_rsa_leaf2_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
    });
    defer b.deinit();

    // A (lower prefix) discovers B and initiates with an auth request
    // followed by the handshake request.
    try a.onParticipantDiscovered(prefix_b, b.identityToken());
    var auth_request = a.popOutbound().?;
    defer auth_request.deinit(testing.allocator);
    var request = a.popOutbound().?;
    defer request.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x01, 0x00, 0x00 }, request.payload[0..4]);
    try testing.expectEqual(@as(usize, 0), request.payload.len % 4);
    // B ignores A's discovery (replier) but accepts the messages.
    try b.onParticipantDiscovered(prefix_a, a.identityToken());
    try testing.expect(b.popOutbound() == null);
    try b.onStatelessMessage(prefix_a, auth_request.payload);
    try testing.expect(b.popOutbound() == null);
    try b.onStatelessMessage(prefix_a, request.payload);
    var reply = b.popOutbound().?;
    defer reply.deinit(testing.allocator);
    try a.onStatelessMessage(prefix_b, reply.payload);
    var final = a.popOutbound().?;
    defer final.deinit(testing.allocator);
    try b.onStatelessMessage(prefix_a, final.payload);
    try testing.expect(b.popOutbound() == null);

    try testing.expect(a.isAuthenticated(prefix_b));
    try testing.expect(b.isAuthenticated(prefix_a));
    const secret_a = a.sharedSecret(prefix_b).?;
    const secret_b = b.sharedSecret(prefix_a).?;
    try testing.expectEqualSlices(u8, &secret_a, &secret_b);
    try testing.expectEqualSlices(
        u8,
        &a.keyExchangeMaterial(prefix_b).?.master_salt,
        &b.keyExchangeMaterial(prefix_a).?.master_salt,
    );
    try testing.expectEqualSlices(
        u8,
        &a.keyExchangeMaterial(prefix_b).?.master_sender_key,
        &b.keyExchangeMaterial(prefix_a).?.master_sender_key,
    );
}

test "security participant: duplicate discovery is idempotent and peers can be dropped" {
    var a = try Context.init(testing.allocator, prefix_a, .{
        .certificate_der = test_rsa_leaf_der,
        .private_key_der = test_rsa_leaf_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
    });
    defer a.deinit();
    var b = try Context.init(testing.allocator, prefix_b, .{
        .certificate_der = test_rsa_leaf2_der,
        .private_key_der = test_rsa_leaf2_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
    });
    defer b.deinit();

    try a.onParticipantDiscovered(prefix_b, b.identityToken());
    var first = a.popOutbound().?;
    first.deinit(testing.allocator);
    var second = a.popOutbound().?;
    second.deinit(testing.allocator);
    try a.onParticipantDiscovered(prefix_b, b.identityToken());
    try testing.expect(a.popOutbound() == null);
    a.dropPeer(prefix_b);
    try testing.expect(!a.isAuthenticated(prefix_b));
    try a.onParticipantDiscovered(prefix_b, b.identityToken());
    var third = a.popOutbound().?;
    third.deinit(testing.allocator);
    var fourth = a.popOutbound().?;
    fourth.deinit(testing.allocator);
}

const test_permissions_p7s = @embedFile("testdata/test_permissions.p7s");
const test_permissions_leaf2_p7s = @embedFile("testdata/test_permissions_leaf2.p7s");

test "security participant: verified remote permissions gate endpoint operations" {
    var a = try Context.init(testing.allocator, prefix_a, .{
        .certificate_der = test_rsa_leaf_der,
        .private_key_der = test_rsa_leaf_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
        .permissions = test_permissions_p7s,
    });
    defer a.deinit();
    var b = try Context.init(testing.allocator, prefix_b, .{
        .certificate_der = test_rsa_leaf2_der,
        .private_key_der = test_rsa_leaf2_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
        .permissions = test_permissions_leaf2_p7s,
    });
    defer b.deinit();

    // Run the full handshake; each side verifies the peer's permissions
    // document against the CA and against the certificate subject.
    try a.onParticipantDiscovered(prefix_b, b.identityToken());
    var auth_request = a.popOutbound().?;
    defer auth_request.deinit(testing.allocator);
    var request = a.popOutbound().?;
    defer request.deinit(testing.allocator);
    try b.onParticipantDiscovered(prefix_a, a.identityToken());
    try b.onStatelessMessage(prefix_a, auth_request.payload);
    try b.onStatelessMessage(prefix_a, request.payload);
    var reply = b.popOutbound().?;
    defer reply.deinit(testing.allocator);
    try a.onStatelessMessage(prefix_b, reply.payload);
    var final = a.popOutbound().?;
    defer final.deinit(testing.allocator);
    try b.onStatelessMessage(prefix_a, final.payload);
    try testing.expect(a.isAuthenticated(prefix_b));
    try testing.expect(b.isAuthenticated(prefix_a));

    // B's document allows publish/subscribe on ddsz/* in domains 0..230.
    try testing.expectEqual(true, a.remoteAllows(prefix_b, 0, "ddsz/interop", "", &.{}, .subscribe).?);
    try testing.expectEqual(false, a.remoteAllows(prefix_b, 0, "other/topic", "", &.{}, .subscribe).?);
    try testing.expectEqual(false, a.remoteAllows(prefix_b, 231, "ddsz/interop", "", &.{}, .publish).?);
    // A's document is equivalent.
    try testing.expectEqual(true, b.remoteAllows(prefix_a, 0, "ddsz/interop", "", &.{}, .publish).?);
    try testing.expectEqual(false, b.remoteAllows(prefix_a, 0, "other/topic", "", &.{}, .publish).?);
}

const LogCapture = struct {
    count: usize = 0,
    started: usize = 0,
    completed: usize = 0,
    warnings: usize = 0,
    last_message: [128]u8 = [_]u8{0} ** 128,
    last_message_len: usize = 0,

    fn sink(context: ?*anyopaque, event: security_log.Event) void {
        const self: *LogCapture = @ptrCast(@alignCast(context.?));
        self.count += 1;
        if (std.mem.eql(u8, event.message, "authentication started")) self.started += 1;
        if (std.mem.eql(u8, event.message, "authentication complete")) self.completed += 1;
        if (event.severity == .warning or event.severity == .err or event.severity == .critical) self.warnings += 1;
        const len = @min(event.message.len, self.last_message.len);
        @memcpy(self.last_message[0..len], event.message[0..len]);
        self.last_message_len = len;
    }
};

test "security logging: handshake outcomes are reported" {
    var capture_a = LogCapture{};
    var capture_b = LogCapture{};
    var a = try Context.init(testing.allocator, prefix_a, .{
        .certificate_der = test_rsa_leaf_der,
        .private_key_der = test_rsa_leaf_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
        .logging = .{ .context = &capture_a, .sink = LogCapture.sink },
    });
    defer a.deinit();
    var b = try Context.init(testing.allocator, prefix_b, .{
        .certificate_der = test_rsa_leaf2_der,
        .private_key_der = test_rsa_leaf2_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
        .logging = .{ .context = &capture_b, .sink = LogCapture.sink },
    });
    defer b.deinit();

    try a.onParticipantDiscovered(prefix_b, b.identityToken());
    var auth_request = a.popOutbound().?;
    defer auth_request.deinit(testing.allocator);
    var request = a.popOutbound().?;
    defer request.deinit(testing.allocator);
    try b.onStatelessMessage(prefix_a, auth_request.payload);
    try b.onStatelessMessage(prefix_a, request.payload);
    var reply = b.popOutbound().?;
    defer reply.deinit(testing.allocator);
    try a.onStatelessMessage(prefix_b, reply.payload);
    var final = a.popOutbound().?;
    defer final.deinit(testing.allocator);
    try b.onStatelessMessage(prefix_a, final.payload);

    try testing.expect(a.isAuthenticated(prefix_b));
    try testing.expect(b.isAuthenticated(prefix_a));
    try testing.expectEqual(@as(usize, 1), capture_a.started);
    try testing.expectEqual(@as(usize, 1), capture_a.completed);
    try testing.expectEqual(@as(usize, 1), capture_b.completed);
    try testing.expectEqual(@as(usize, 0), capture_a.warnings);
    try testing.expectEqual(@as(usize, 0), capture_b.warnings);
}

test "security logging: untrusted handshake is reported as a warning" {
    var capture_b = LogCapture{};
    var a = try Context.init(testing.allocator, prefix_a, .{
        .certificate_der = @embedFile("testdata/test_crl_leaf.der"),
        .private_key_der = @embedFile("testdata/test_crl_leaf.key.der"),
        .ca_der = @embedFile("testdata/test_crl_ca.der"),
        .trusted_ca_der = @embedFile("testdata/test_crl_ca.der"),
    });
    defer a.deinit();
    var b = try Context.init(testing.allocator, prefix_b, .{
        .certificate_der = test_rsa_leaf2_der,
        .private_key_der = test_rsa_leaf2_key,
        .ca_der = test_ca_der,
        .trusted_ca_der = test_ca_der,
        .logging = .{ .context = &capture_b, .sink = LogCapture.sink },
    });
    defer b.deinit();

    try a.onParticipantDiscovered(prefix_b, b.identityToken());
    var auth_request = a.popOutbound().?;
    defer auth_request.deinit(testing.allocator);
    var request = a.popOutbound().?;
    defer request.deinit(testing.allocator);
    try b.onStatelessMessage(prefix_a, auth_request.payload);
    try testing.expectError(error.InvalidCertificate, b.onStatelessMessage(prefix_a, request.payload));
    try testing.expect(capture_b.warnings >= 1);
    try testing.expect(std.mem.indexOf(u8, capture_b.last_message[0..capture_b.last_message_len], "handshake reply failed") != null);
}
