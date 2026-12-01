//! TLS 1.3 transport for RTPS over TCP (DDS-Security transport binding).
//!
//! The wrapper drives vail's incremental TLS 1.3 client/server state machines
//! over caller-supplied byte buffers so the participant event loop can keep
//! using non-blocking sockets. Identity material is the same X.509 DER form
//! the DDS-Security plugin already consumes.

const std = @import("std");
const vail = @import("vail");
const security_cert = @import("../dds/security_cert.zig");

const tls = vail.tls;

/// Upper bounds for the server flight and post-handshake messages. They cover
/// a leaf+CA RSA chain with room for TLS 1.3 extensions.
pub const MAX_SERVER_FLIGHT: usize = 64 * 1024;
pub const MAX_POST_HANDSHAKE: usize = 16 * 1024;

const ClientInner = tls.client_connection.ClientConnection(MAX_SERVER_FLIGHT, MAX_POST_HANDSHAKE);
const ServerInner = tls.server_connection.ServerConnection(MAX_SERVER_FLIGHT, MAX_POST_HANDSHAKE);

pub const Config = struct {
    /// DER-encoded leaf certificate, optionally followed by intermediates.
    /// All DER slices must stay valid for the connection lifetime.
    certificate_chain: []const []const u8,
    /// DER-encoded PKCS#1 or PKCS#8 RSA private key matching the leaf.
    private_key_der: []const u8,
    /// DER-encoded CA certificate used to verify the peer chain.
    trusted_ca_der: []const u8,
    /// SNI name sent by the client. The server does not select identities.
    server_name: ?[]const u8 = null,
    /// Require and verify a client certificate (mutual TLS).
    require_client_certificate: bool = true,
};

pub const Event = union(enum) {
    /// Handshake progress; more bytes are needed or produced.
    progress,
    /// The handshake completed. Application records may now be sealed/opened.
    established,
    /// The peer sent a TLS alert.
    alert: tls.alert.Alert,
};

pub const ReceiveResult = struct {
    consumed: usize,
    event: Event,
};

pub const OpenResult = struct {
    consumed: usize,
    /// Borrowed application data, valid until the next `open` call.
    data: ?[]const u8 = null,
};

pub const SealFragmentResult = tls.connection.SealFragmentResult;

fn randomBytes(bytes: []u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rc = std.os.linux.getrandom(bytes.ptr + offset, bytes.len - offset, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.RandomFailed;
        const filled: usize = @intCast(rc);
        if (filled == 0) return error.RandomFailed;
        offset += filled;
    }
}

const Trust = struct {
    ca_der: []const u8,
};

fn verifyTrust(context: ?*anyopaque, trust: tls.auth.TrustContext) anyerror!void {
    const self: *const Trust = @ptrCast(@alignCast(context orelse return error.MissingTrustContext));
    if (trust.chain.len == 0) return error.InvalidCertificate;
    const ca = try security_cert.Certificate.parseDer(self.ca_der);
    var previous = try security_cert.Certificate.parseDer(trust.chain[0]);
    var timespec: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.REALTIME, &timespec);
    const now: i64 = @intCast(timespec.sec);
    for (trust.chain[1..]) |der| {
        const issuer = try security_cert.Certificate.parseDer(der);
        try previous.verifyChain(&issuer, now);
        previous = issuer;
    }
    try previous.verifyChain(&ca, now);
}

fn verifier(trust: *const Trust) tls.auth.ClientVerifier {
    return .{
        .verify_trust = verifyTrust,
        .context = @ptrCast(@constCast(trust)),
    };
}

fn prepareKey(gpa: std.mem.Allocator, der: []const u8) !*vail.crypto.rsa.PreparedPrivateKey {
    const key = try vail.crypto.rsa.PrivateKey.fromDer(der);
    const prepared = try gpa.create(vail.crypto.rsa.PreparedPrivateKey);
    errdefer gpa.destroy(prepared);
    prepared.* = try key.prepare();
    return prepared;
}

fn signer(prepared: *vail.crypto.rsa.PreparedPrivateKey) tls.auth.Signer {
    return .{ .rsa_pss = .{
        .prepared_key = prepared,
        .io = std.Io.Threaded.global_single_threaded.io(),
    } };
}

pub const Client = struct {
    gpa: std.mem.Allocator,
    trust: Trust,
    prepared: *vail.crypto.rsa.PreparedPrivateKey,
    chain: []const []const u8,
    server_name: ?[]const u8,
    key_material: tls.key_exchange.ClientKeyMaterial,
    inner: ClientInner,
    established: ?ClientInner.Established = null,

    pub fn create(gpa: std.mem.Allocator, config: *const Config) !*Client {
        if (config.certificate_chain.len == 0) return error.EmptyCertificateChain;
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .trust = .{ .ca_der = config.trusted_ca_der },
            .prepared = try prepareKey(gpa, config.private_key_der),
            .chain = config.certificate_chain,
            .server_name = config.server_name,
            .key_material = undefined,
            .inner = undefined,
        };
        errdefer self.prepared.deinit();
        self.key_material = .{ .x25519 = undefined };
        try randomBytes(&self.key_material.x25519);
        return self;
    }

    /// Append the ClientHello record to `out`.
    pub fn start(self: *Client, out: *std.ArrayList(u8)) !void {
        const signer_value = signer(self.prepared);
        const config = tls.client_connection.Config{
            .allocator = self.gpa,
            .random = blk: {
                var random: [32]u8 = undefined;
                try randomBytes(&random);
                break :blk random;
            },
            .server_name = self.server_name,
            .key_material = &self.key_material,
            .server_verifier = verifier(&self.trust),
            .client_identity = .{
                .certificate_chain = self.chain,
                .signer = signer_value,
            },
        };
        try self.inner.initInto(config, out);
    }

    /// Feed transport bytes and append any handshake output to `out`.
    pub fn receive(self: *Client, input: []const u8, out: *std.ArrayList(u8)) !ReceiveResult {
        var established: ClientInner.Established = undefined;
        const result = try self.inner.receiveInto(input, out, &established);
        var event: Event = .progress;
        if (result.event) |received| switch (received) {
            .established => {
                self.established = established;
                event = .established;
            },
            .peer_alert => |alert| event = .{ .alert = alert },
            else => {},
        };
        return .{ .consumed = result.consumed, .event = event };
    }

    pub fn seal(self: *Client, plaintext: []const u8, out: []u8) !usize {
        const established = if (self.established) |*value| value else return error.NotEstablished;
        return established.application.sealApplicationData(plaintext, out);
    }

    /// Seal one TLS record of at most `max_plaintext` bytes. Repeated calls
    /// with the unconsumed suffix fragment a large RTPS message.
    pub fn sealFragment(self: *Client, plaintext: []const u8, max_plaintext: usize, out: []u8) !SealFragmentResult {
        const established = if (self.established) |*value| value else return error.NotEstablished;
        return established.application.sealApplicationDataFragment(plaintext, max_plaintext, out);
    }

    pub fn open(self: *Client, input: []const u8) !OpenResult {
        const established = if (self.established) |*value| value else return error.NotEstablished;
        const result = try established.application.receive(input);
        return .{
            .consumed = result.consumed,
            .data = if (result.event) |event| switch (event) {
                .application_data => |bytes| bytes,
                else => null,
            } else null,
        };
    }

    pub fn destroy(self: *Client) void {
        if (self.established) |*established| established.deinit();
        self.inner.deinit();
        self.prepared.deinit();
        self.gpa.destroy(self.prepared);
        self.gpa.destroy(self);
    }
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    trust: Trust,
    prepared: *vail.crypto.rsa.PreparedPrivateKey,
    chain: []const []const u8,
    key_material: tls.key_exchange.ServerKeyMaterial,
    inner: ServerInner,
    established: ?ServerInner.Established = null,

    pub fn create(gpa: std.mem.Allocator, config: *const Config) !*Server {
        if (config.certificate_chain.len == 0) return error.EmptyCertificateChain;
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .trust = .{ .ca_der = config.trusted_ca_der },
            .prepared = try prepareKey(gpa, config.private_key_der),
            .chain = config.certificate_chain,
            .key_material = undefined,
            .inner = undefined,
        };
        errdefer self.prepared.deinit();
        self.key_material = .{ .x25519 = undefined };
        try randomBytes(&self.key_material.x25519);
        const policy = if (config.require_client_certificate)
            tls.client_auth.ServerPolicy{ .verifier = verifier(&self.trust) }
        else
            null;
        var server_random: [32]u8 = undefined;
        try randomBytes(&server_random);
        self.inner = ServerInner.init(.{
            .allocator = gpa,
            .policy = .{},
            .server_random = server_random,
            .key_material = &self.key_material,
            .certificate_chain = self.chain,
            .signer = signer(self.prepared),
            .client_auth = if (config.require_client_certificate) .{} else null,
            .client_auth_policy = policy,
        });
        return self;
    }

    /// Feed transport bytes and append any handshake output to `out`.
    pub fn receive(self: *Server, input: []const u8, out: *std.ArrayList(u8)) !ReceiveResult {
        var established: ServerInner.Established = undefined;
        const start = out.items.len;
        const result = try self.inner.receiveInto(input, out, &established);
        var event: Event = .progress;
        if (result.event) |received| switch (received) {
            .established => {
                self.established = established;
                event = .established;
            },
            .peer_alert => |alert| event = .{ .alert = alert },
            .server_flight, .hello_retry_request => {
                try frameCleartextHandshake(self.gpa, out, start);
            },
            else => {},
        };
        return .{ .consumed = result.consumed, .event = event };
    }

    pub fn seal(self: *Server, plaintext: []const u8, out: []u8) !usize {
        const established = if (self.established) |*value| value else return error.NotEstablished;
        return established.application.sealApplicationData(plaintext, out);
    }

    /// Seal one TLS record of at most `max_plaintext` bytes. Repeated calls
    /// with the unconsumed suffix fragment a large RTPS message.
    pub fn sealFragment(self: *Server, plaintext: []const u8, max_plaintext: usize, out: []u8) !SealFragmentResult {
        const established = if (self.established) |*value| value else return error.NotEstablished;
        return established.application.sealApplicationDataFragment(plaintext, max_plaintext, out);
    }

    pub fn open(self: *Server, input: []const u8) !OpenResult {
        const established = if (self.established) |*value| value else return error.NotEstablished;
        const result = try established.application.receive(input);
        return .{
            .consumed = result.consumed,
            .data = if (result.event) |event| switch (event) {
                .application_data => |bytes| bytes,
                else => null,
            } else null,
        };
    }

    pub fn destroy(self: *Server) void {
        if (self.established) |*established| established.deinit();
        self.inner.deinit();
        self.prepared.deinit();
        self.gpa.destroy(self.prepared);
        self.gpa.destroy(self);
    }
};

/// vail's server flight writer appends the cleartext ServerHello as a bare
/// handshake message and only frames the encrypted records that follow. Wrap
/// the cleartext message in its TLS record header so the output is wire-ready.
fn frameCleartextHandshake(gpa: std.mem.Allocator, out: *std.ArrayList(u8), start: usize) !void {
    if (out.items.len - start < 4) return;
    const first = out.items[start];
    if (first >= 20 and first <= 23) return; // already a record
    const body_len = (@as(usize, out.items[start + 1]) << 16) |
        (@as(usize, out.items[start + 2]) << 8) |
        out.items[start + 3];
    const message_len = 4 + body_len;
    if (out.items.len - start < message_len) return;
    var header = [5]u8{ 22, 3, 3, 0, 0 };
    std.mem.writeInt(u16, header[3..5], @intCast(message_len), .big);
    try out.insertSlice(gpa, start, &header);
}

fn deliver(conn: anytype, input: []const u8, out: *std.ArrayList(u8)) !bool {
    var offset: usize = 0;
    var established = false;
    var idle: usize = 0;
    while (true) {
        const result = try conn.receive(input[offset..], out);
        offset += result.consumed;
        switch (result.event) {
            .established => established = true,
            .alert => return error.PeerAlert,
            else => {},
        }
        if (offset >= input.len) break;
        if (result.consumed == 0) {
            idle += 1;
            if (idle > 8) break;
        }
    }
    return established;
}

test "TLS 1.3 client and server exchange application data" {
    const leaf = @embedFile("../dds/testdata/test_rsa_leaf.der");
    const key = @embedFile("../dds/testdata/test_rsa_leaf.key.der");
    const ca = @embedFile("../dds/testdata/test_ca.der");
    const chains = [_][]const u8{leaf};
    const config = Config{
        .certificate_chain = &chains,
        .private_key_der = key,
        .trusted_ca_der = ca,
    };
    const gpa = std.testing.allocator;
    var client = try Client.create(gpa, &config);
    defer client.destroy();
    var server = try Server.create(gpa, &config);
    defer server.destroy();

    var client_out: std.ArrayList(u8) = .empty;
    defer client_out.deinit(gpa);
    var server_out: std.ArrayList(u8) = .empty;
    defer server_out.deinit(gpa);

    try client.start(&client_out);
    var client_ready = false;
    var server_ready = false;
    var rounds: usize = 0;
    while (!client_ready or !server_ready) : (rounds += 1) {
        if (rounds > 8) return error.HandshakeStuck;
        if (client_out.items.len != 0) {
            const input = try gpa.dupe(u8, client_out.items);
            defer gpa.free(input);
            client_out.clearRetainingCapacity();
            if (try deliver(server, input, &server_out)) server_ready = true;
        }
        if (server_out.items.len != 0) {
            const input = try gpa.dupe(u8, server_out.items);
            defer gpa.free(input);
            server_out.clearRetainingCapacity();
            if (try deliver(client, input, &client_out)) client_ready = true;
        }
    }

    var record: [512]u8 = undefined;
    const sealed = try client.seal("ping", &record);
    const opened = try server.open(record[0..sealed]);
    try std.testing.expectEqual(@as(usize, sealed), opened.consumed);
    try std.testing.expectEqualStrings("ping", opened.data.?);

    const reply = try server.seal("pong", &record);
    const received = try client.open(record[0..reply]);
    try std.testing.expectEqualStrings("pong", received.data.?);
}
