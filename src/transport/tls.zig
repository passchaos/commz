//! TLS 1.2/1.3 frame transport over `netz`'s vail-backed TLS streams.
//!
//! The local adapter uses `netz.tls.testing`'s deterministic localhost identity
//! and a pinned P-256 public key. Production callers should supply their own
//! identity and trust policy. Frames use the same header/compression path as
//! the TCP adapter.

const std = @import("std");
const netz = @import("netz");
const vail = @import("vail");
const tcp = @import("tcp.zig");
const compression = @import("compression.zig");

pub const Frame = tcp.Frame;
pub const FrameHeader = tcp.FrameHeader;
pub const Kind = tcp.Kind;
pub const frame_header_bytes = tcp.frame_header_bytes;
pub const max_frame_bytes = tcp.max_frame_bytes;
pub const flag_compressed = tcp.flag_compressed;

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    certificate_der: [netz.tls.testing.certificate_der_len]u8,
    certificate_chain: [1][]const u8,
    identity: vail.tls.auth.ServerIdentity,
    identity_file: ?netz.tls.server_identity_file.Identity = null,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, bind_address: std.Io.net.IpAddress) !*Server {
        const server = try allocator.create(Server);
        errdefer allocator.destroy(server);
        std.base64.standard.Decoder.decode(
            &server.certificate_der,
            netz.tls.testing.certificate_base64,
        ) catch return error.InvalidCertificate;
        server.certificate_chain = .{server.certificate_der[0..]};
        const key_pair = try netz.tls.testing.serverKeyPair();
        server.identity = .{
            .certificate_chain = &server.certificate_chain,
            .signer = .{ .ecdsa_p256_sha256 = .{ .key_pair = key_pair } },
        };
        server.identity_file = null;
        server.allocator = allocator;
        server.io = io;
        server.listener = try netz.runtime.listenTcp(io, bind_address, .{});
        return server;
    }

    /// Load a PEM certificate chain and private key from files. The identity
    /// stays alive for the server lifetime and is used for every handshake.
    pub fn createFromFiles(
        allocator: std.mem.Allocator,
        io: std.Io,
        bind_address: std.Io.net.IpAddress,
        certificate_path: []const u8,
        private_key_path: []const u8,
    ) !*Server {
        const server = try allocator.create(Server);
        errdefer allocator.destroy(server);
        server.identity_file = try netz.tls.server_identity_file.load(
            allocator,
            io,
            std.Io.Dir.cwd(),
            certificate_path,
            private_key_path,
        );
        errdefer server.identity_file.?.deinit();
        server.identity = server.identity_file.?.serverIdentity();
        server.allocator = allocator;
        server.io = io;
        server.listener = try netz.runtime.listenTcp(io, bind_address, .{});
        return server;
    }

    pub fn deinit(self: *Server) void {
        if (self.identity_file) |*identity| identity.deinit();
        self.listener.deinit(self.io);
        self.allocator.destroy(self);
    }

    pub fn address(self: *const Server) std.Io.net.IpAddress {
        return self.listener.socket.address;
    }

    pub fn accept(self: *Server) !Connection {
        const stream = try self.listener.accept(self.io);
        const tls = try netz.tls.stream.ServerConnection.init(self.allocator, self.io, stream, .{
            .identity = self.identity,
            .require_alpn = false,
            .handshake_timeout = .fromMilliseconds(5000),
        });
        return .{
            .allocator = self.allocator,
            .io = self.io,
            .inner = .{ .server = tls },
        };
    }
};

pub const Client = struct {
    pub fn connect(allocator: std.mem.Allocator, io: std.Io, address: std.Io.net.IpAddress) !Connection {
        const stream = try netz.stream.connect.ip(io, address, null);
        const key_pair = try netz.tls.testing.serverKeyPair();
        const verifier = vail.tls.auth.ClientVerifier{
            .pinned_ecdsa_p256_public_key = key_pair.public_key.toUncompressedSec1(),
        };
        const tls = try netz.tls.stream.ClientConnection.init(allocator, io, stream, .{
            .server_name = "localhost",
            .server_verifier = verifier,
            .handshake_timeout = .fromMilliseconds(5000),
        });
        return .{
            .allocator = allocator,
            .io = io,
            .inner = .{ .client = tls },
        };
    }

    /// Connect with a PEM CA bundle and DNS hostname verification.
    pub fn connectWithCa(
        allocator: std.mem.Allocator,
        io: std.Io,
        address: std.Io.net.IpAddress,
        ca_path: []const u8,
        server_name: []const u8,
    ) !Connection {
        const pem = try std.Io.Dir.cwd().readFileAlloc(
            io,
            ca_path,
            allocator,
            .limited(4 * 1024 * 1024),
        );
        defer allocator.free(pem);
        const now_seconds = std.Io.Timestamp.now(io, .real).toSeconds();
        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(allocator);
        try addPemToBundle(allocator, &bundle, pem, now_seconds);
        var lock: std.Io.RwLock = .init;

        const stream = try netz.stream.connect.ip(io, address, null);
        const tls = try netz.tls.stream.ClientConnection.initVerified(allocator, io, stream, .{
            .server_name = server_name,
            .ca_bundle = .{ .bundle = &bundle, .lock = &lock },
            .verify_host = true,
            .handshake_timeout = .fromMilliseconds(5000),
        });
        return .{
            .allocator = allocator,
            .io = io,
            .inner = .{ .client = tls },
        };
    }
};

pub const Connection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    inner: union(enum) {
        server: *netz.tls.stream.ServerConnection,
        client: *netz.tls.stream.ClientConnection,
    },

    pub fn deinit(self: *Connection) void {
        switch (self.inner) {
            .server => |connection| connection.deinit(),
            .client => |connection| connection.deinit(),
        }
    }

    pub fn send(self: *Connection, kind: Kind, stream_id: u32, payload: []const u8) !void {
        if (payload.len > max_frame_bytes) return error.FrameTooLarge;
        var header = FrameHeader{
            .kind = @intFromEnum(kind),
            .stream_id = stream_id,
        };
        var transmitted = payload;
        var compressed: ?[]u8 = null;
        defer if (compressed) |bytes| self.allocator.free(bytes);
        if (payload.len >= compression.threshold_bytes) {
            compressed = try compression.compress(self.allocator, payload);
            if (compressed) |bytes| {
                transmitted = bytes;
                header.flags |= flag_compressed;
            }
        }
        header.payload_len = @intCast(transmitted.len);
        try self.writeAll(std.mem.asBytes(&header));
        try self.writeAll(transmitted);
    }

    pub fn receive(self: *Connection) !Frame {
        var header_bytes: [frame_header_bytes]u8 = undefined;
        try self.readExact(&header_bytes);
        var header = std.mem.bytesToValue(FrameHeader, &header_bytes);
        try header.validate();

        const transmitted = try self.allocator.alloc(u8, header.payload_len);
        errdefer self.allocator.free(transmitted);
        try self.readExact(transmitted);

        if (header.flags & flag_compressed != 0) {
            const payload = compression.decompress(self.allocator, transmitted, max_frame_bytes) catch |err| switch (err) {
                error.OutputTooLarge => return error.FrameTooLarge,
                else => return err,
            };
            self.allocator.free(transmitted);
            header.payload_len = @intCast(payload.len);
            header.flags &= ~flag_compressed;
            return .{ .header = header, .payload = payload };
        }
        return .{ .header = header, .payload = transmitted };
    }

    fn writeAll(self: *Connection, bytes: []const u8) !void {
        switch (self.inner) {
            .server => |connection| try connection.writeAll(bytes),
            .client => |connection| try connection.writeAll(bytes),
        }
    }

    fn readExact(self: *Connection, out: []u8) !void {
        var offset: usize = 0;
        while (offset < out.len) {
            const read_count = switch (self.inner) {
                .server => |connection| try connection.read(out[offset..]),
                .client => |connection| try connection.read(out[offset..]),
            };
            if (read_count == 0) return error.EndOfStream;
            offset += read_count;
        }
    }
};

fn addPemToBundle(
    allocator: std.mem.Allocator,
    bundle: *std.crypto.Certificate.Bundle,
    pem: []const u8,
    now_seconds: i64,
) !void {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    var position: usize = 0;
    while (std.mem.indexOfPos(u8, pem, position, begin_marker)) |begin| {
        const encoded_start = begin + begin_marker.len;
        const end = std.mem.indexOfPos(u8, pem, encoded_start, end_marker) orelse return error.InvalidPem;
        const encoded = std.mem.trim(u8, pem[encoded_start..end], " \t\r\n");
        var significant_len: usize = 0;
        for (encoded) |byte| switch (byte) {
            ' ', '\t', '\r', '\n' => {},
            else => significant_len += 1,
        };
        const capacity = try std.base64.standard.Decoder.calcSizeUpperBound(significant_len);
        const decoded = try allocator.alloc(u8, capacity);
        defer allocator.free(decoded);
        const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const decoded_len = try decoder.decode(decoded, encoded);
        const start = bundle.bytes.items.len;
        try bundle.bytes.appendSlice(allocator, decoded[0..decoded_len]);
        bundle.parseCert(allocator, @intCast(start), now_seconds) catch |err| {
            bundle.bytes.items.len = start;
            return err;
        };
        position = end + end_marker.len;
    }
}

test "transport: TLS loopback frame round trip" {
    var backend = try netz.runtime.Backend.init(std.testing.allocator);
    defer backend.deinit();
    const io = backend.io();

    const server = try Server.create(std.testing.allocator, io, .{ .ip4 = .loopback(0) });
    defer server.deinit();

    const Echo = struct {
        server: *Server,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.err = err;
            };
        }

        fn serve(self: *@This()) !void {
            var connection = try self.server.accept();
            defer connection.deinit();
            var frame = try connection.receive();
            defer frame.deinit(connection.allocator);
            const kind = std.enums.fromInt(Kind, frame.header.kind) orelse return error.InvalidKind;
            try connection.send(kind, frame.header.stream_id, frame.payload);
        }
    };
    var echo = Echo{ .server = server };
    var task = io.async(Echo.run, .{&echo});
    defer _ = task.cancel(io);

    var connection = try Client.connect(std.testing.allocator, io, server.address());
    defer connection.deinit();

    const payload = "commz tls payload " ** 300;
    try connection.send(.data, 55, payload);
    var frame = try connection.receive();
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.data, std.enums.fromInt(Kind, frame.header.kind).?);
    try std.testing.expectEqual(@as(u32, 55), frame.header.stream_id);
    try std.testing.expectEqualStrings(payload, frame.payload);
    try std.testing.expectEqual(@as(u32, 0), frame.header.flags & flag_compressed);

    task.await(io);
    if (echo.err) |err| return err;
}

test "transport: TLS hostile frame headers are rejected" {
    var header = FrameHeader{ .payload_len = 8 };
    try header.validate();
    header.magic = 0;
    try std.testing.expectError(error.InvalidMagic, header.validate());
}

test "transport: TLS file identity and CA verification round trip" {
    var backend = try netz.runtime.Backend.init(std.testing.allocator);
    defer backend.deinit();
    const io = backend.io();

    const server = try Server.createFromFiles(
        std.testing.allocator,
        io,
        .{ .ip4 = .loopback(0) },
        "test/fixtures/tls/server.crt",
        "test/fixtures/tls/server.key",
    );
    defer server.deinit();

    const Echo = struct {
        server: *Server,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.err = err;
            };
        }

        fn serve(self: *@This()) !void {
            var connection = try self.server.accept();
            defer connection.deinit();
            var frame = try connection.receive();
            defer frame.deinit(connection.allocator);
            const kind = std.enums.fromInt(Kind, frame.header.kind) orelse return error.InvalidKind;
            try connection.send(kind, frame.header.stream_id, frame.payload);
        }
    };
    var echo = Echo{ .server = server };
    var task = io.async(Echo.run, .{&echo});
    defer _ = task.cancel(io);

    var connection = try Client.connectWithCa(
        std.testing.allocator,
        io,
        server.address(),
        "test/fixtures/tls/ca.crt",
        "localhost",
    );
    defer connection.deinit();

    const payload = "commz tls file payload " ** 100;
    try connection.send(.data, 66, payload);
    var frame = try connection.receive();
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(payload, frame.payload);

    task.await(io);
    if (echo.err) |err| return err;
}
