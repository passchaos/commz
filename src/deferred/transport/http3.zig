//! HTTP/3 over QUIC frame transport built on `netz`'s HTTP/3 handshake runtime.
//!
//! Each commz frame is sent as a POST body and echoed in the response body. The
//! local adapter uses generated connection ids and keys; it intentionally does
//! not implement certificate verification. This is a request/response adapter,
//! not a persistent QUIC stream.

const std = @import("std");
const netz = @import("netz");
const platform = @import("../platform.zig");
const http2 = @import("http2.zig");

pub const Frame = http2.Frame;
pub const FrameHeader = http2.FrameHeader;
pub const Kind = http2.Kind;
pub const frame_header_bytes = http2.frame_header_bytes;
pub const max_frame_bytes = http2.max_frame_bytes;

pub const path = "/commz/frame";

const quic_limits = netz.http3.runtime.Limits{
    .quic = .{ .max_datagram_size = 4096, .max_frames_per_datagram = 16 },
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    inner: netz.http3.runtime.HandshakeServer,
    local_connection_id: [4]u8,
    random: [32]u8,
    x25519_secret_key: [32]u8,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, bind_address: std.Io.net.IpAddress) !*Server {
        const server = try allocator.create(Server);
        errdefer allocator.destroy(server);
        fillRandom(&server.local_connection_id);
        fillRandom(&server.random);
        fillRandom(&server.x25519_secret_key);
        server.allocator = allocator;
        server.io = io;
        server.inner = try netz.http3.runtime.HandshakeServer.bind(
            allocator,
            io,
            bind_address,
            quic_limits,
            .{
                .handshake = .{
                    .local_connection_id = &server.local_connection_id,
                    .random = server.random,
                    .x25519_secret_key = server.x25519_secret_key,
                    .max_crypto_buffer = 64 * 1024,
                },
                .session = .{
                    .max_stream_buffer = 64 * 1024,
                    .max_stream_frame_data = 512,
                },
            },
        );
        return server;
    }

    pub fn deinit(self: *Server) void {
        self.inner.deinit();
        self.allocator.destroy(self);
    }

    pub fn address(self: *const Server) std.Io.net.IpAddress {
        return self.inner.address();
    }

    pub fn accept(self: *Server) !Connection {
        return .{
            .allocator = self.allocator,
            .inner = try self.inner.accept(),
        };
    }
};

pub const Connection = struct {
    allocator: std.mem.Allocator,
    inner: netz.http3.runtime.HandshakeServerSession,

    pub fn deinit(self: *Connection) void {
        self.inner.deinit();
    }

    pub const ReceivedFrame = struct {
        stream_id: u62,
        frame: Frame,

        pub fn deinit(self: *ReceivedFrame, allocator: std.mem.Allocator) void {
            self.frame.deinit(allocator);
        }
    };

    pub fn readFrame(self: *Connection) !ReceivedFrame {
        var request = try self.inner.receiveRequest();
        defer request.deinit(self.inner.established.connection.endpoint.allocator);
        return .{
            .stream_id = request.stream_id,
            .frame = try http2.decodeBody(self.allocator, request.request.body),
        };
    }

    pub fn writeFrame(self: *Connection, stream_id: u62, header: FrameHeader, payload: []const u8) !void {
        const body = try http2.encodeBody(self.allocator, header, payload);
        defer self.allocator.free(body);
        try self.inner.sendResponse(stream_id, .{ .status = 200, .body = body });
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server_address: std.Io.net.IpAddress,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, server_address: std.Io.net.IpAddress) !*Client {
        const client = try allocator.create(Client);
        client.* = .{ .allocator = allocator, .io = io, .server_address = server_address };
        return client;
    }

    pub fn deinit(self: *Client) void {
        self.allocator.destroy(self);
    }

    pub fn requestFrame(self: *Client, header: FrameHeader, payload: []const u8) !Frame {
        const body = try http2.encodeBody(self.allocator, header, payload);
        defer self.allocator.free(body);

        const uri_text = try std.fmt.allocPrint(
            self.allocator,
            "https://127.0.0.1:{d}{s}",
            .{ self.server_address.ip4.port, path },
        );
        defer self.allocator.free(uri_text);
        const uri = try std.Uri.parse(uri_text);

        var original_dcid: [8]u8 = undefined;
        var local_cid: [4]u8 = undefined;
        var random: [32]u8 = undefined;
        var secret: [32]u8 = undefined;
        fillRandom(&original_dcid);
        fillRandom(&local_cid);
        fillRandom(&random);
        fillRandom(&secret);

        var response = try netz.http3.runtime.HandshakeClient.requestUri(
            self.allocator,
            self.io,
            .{ .ip4 = .loopback(0) },
            uri,
            .{ .method = "POST", .body = body },
            quic_limits,
            .{
                .handshake = .{
                    .original_destination_connection_id = &original_dcid,
                    .local_connection_id = &local_cid,
                    .server_name = "localhost",
                    .random = random,
                    .x25519_secret_key = secret,
                    .max_crypto_buffer = 64 * 1024,
                },
                .session = .{
                    .max_stream_buffer = 64 * 1024,
                    .max_stream_frame_data = 512,
                },
            },
        );
        defer response.deinit(self.allocator);
        if (response.response.status != 200) return error.HttpStatus;
        return http2.decodeBody(self.allocator, response.response.body);
    }
};

fn fillRandom(buffer: []u8) void {
    if (std.c.getrandom(buffer.ptr, buffer.len, 0) != buffer.len) {
        for (buffer, 0..) |*byte, index| byte.* = @truncate(platform.randomU64() +% index);
    }
}

test "transport: HTTP/3 loopback frame round trip" {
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
            var received = try connection.readFrame();
            defer received.deinit(connection.allocator);
            try connection.writeFrame(received.stream_id, received.frame.header, received.frame.payload);
        }
    };
    var echo = Echo{ .server = server };
    var task = io.async(Echo.run, .{&echo});
    defer _ = task.cancel(io);

    const client = try Client.create(std.testing.allocator, io, server.address());
    defer client.deinit();

    const header = FrameHeader{ .stream_id = 88 };
    var frame = try client.requestFrame(header, "hello h3");
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.data, std.enums.fromInt(Kind, frame.header.kind).?);
    try std.testing.expectEqual(@as(u32, 88), frame.header.stream_id);
    try std.testing.expectEqualStrings("hello h3", frame.payload);

    task.await(io);
    if (echo.err) |err| return err;
}
