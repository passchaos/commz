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
        server.allocator = allocator;
        server.io = io;
        server.listener = try netz.runtime.listenTcp(io, bind_address, .{});
        return server;
    }

    pub fn deinit(self: *Server) void {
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
