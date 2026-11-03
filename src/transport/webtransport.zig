//! WebTransport datagram frame adapter built on `netz`'s WebTransport runtime.
//!
//! Each commz frame travels in one WebTransport datagram. This adapter is for
//! low-latency bounded frames; large payloads should use the shared-memory IPC
//! path or a stream backend. The local runtime uses generated ids/keys and no
//! certificate verification.

const std = @import("std");
const netz = @import("netz");
const http2 = @import("http2.zig");

pub const Frame = http2.Frame;
pub const FrameHeader = http2.FrameHeader;
pub const Kind = http2.Kind;
pub const frame_header_bytes = http2.frame_header_bytes;

pub const max_datagram_bytes: usize = 4096;
pub const max_payload_bytes: usize = max_datagram_bytes - frame_header_bytes;

pub const path = "/commz/wt";

const limits = netz.webtransport.runtime.Limits{
    .http3 = .{ .quic = .{ .max_datagram_size = 4096, .max_frames_per_datagram = 8 } },
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    inner: netz.webtransport.runtime.Server,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, bind_address: std.Io.net.IpAddress) !*Server {
        const server = try allocator.create(Server);
        errdefer allocator.destroy(server);
        server.* = .{
            .allocator = allocator,
            .io = io,
            .inner = try netz.webtransport.runtime.Server.bind(allocator, io, bind_address, limits),
        };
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
            .server = self,
            .accepted = try self.inner.accept(),
            .peer = null,
        };
    }
};

pub const Connection = struct {
    allocator: std.mem.Allocator,
    server: *Server,
    accepted: netz.webtransport.runtime.AcceptedSession,
    peer: ?std.Io.net.IpAddress,

    pub fn deinit(self: *Connection) void {
        self.accepted.deinit(self.allocator);
    }

    pub fn readFrame(self: *Connection) !Frame {
        var datagram = try self.server.inner.receiveDatagram();
        defer datagram.deinit(self.allocator);
        if (datagram.datagram.session_id.value != self.accepted.session_id.value) {
            return error.UnexpectedSession;
        }
        self.peer = datagram.quic_datagram.from;
        return http2.decodeBody(self.allocator, datagram.datagram.payload);
    }

    pub fn writeFrame(self: *Connection, header: FrameHeader, payload: []const u8) !void {
        const peer = self.peer orelse return error.NoPeer;
        const body = try encodeDatagram(self.allocator, header, payload);
        defer self.allocator.free(body);
        try self.server.inner.sendDatagram(peer, self.accepted.session_id, body);
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    inner: netz.webtransport.runtime.ClientSession,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, server_address: std.Io.net.IpAddress) !*Client {
        const client = try allocator.create(Client);
        errdefer allocator.destroy(client);
        client.* = .{
            .allocator = allocator,
            .inner = try netz.webtransport.runtime.ClientSession.connect(
                allocator,
                io,
                .{ .ip4 = .loopback(0) },
                server_address,
                .{
                    .authority = "localhost",
                    .path = path,
                    .origin = "https://localhost",
                    .limits = limits,
                },
            ),
        };
        return client;
    }

    pub fn deinit(self: *Client) void {
        self.inner.deinit();
        self.allocator.destroy(self);
    }

    pub fn sendFrame(self: *Client, header: FrameHeader, payload: []const u8) !void {
        const body = try encodeDatagram(self.allocator, header, payload);
        defer self.allocator.free(body);
        try self.inner.sendDatagram(body);
    }

    pub fn receiveFrame(self: *Client) !Frame {
        var datagram = try self.inner.receiveDatagram();
        defer datagram.deinit(self.allocator);
        return http2.decodeBody(self.allocator, datagram.datagram.payload);
    }
};

fn encodeDatagram(allocator: std.mem.Allocator, header: FrameHeader, payload: []const u8) ![]u8 {
    if (payload.len > max_payload_bytes) return error.FrameTooLarge;
    var copy = header;
    copy.payload_len = @intCast(payload.len);
    const body = try allocator.alloc(u8, frame_header_bytes + payload.len);
    @memcpy(body[0..frame_header_bytes], std.mem.asBytes(&copy));
    @memcpy(body[frame_header_bytes..], payload);
    return body;
}

test "transport: WebTransport datagram frame round trip" {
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
            var frame = try connection.readFrame();
            defer frame.deinit(connection.allocator);
            try connection.writeFrame(frame.header, frame.payload);
        }
    };
    var echo = Echo{ .server = server };
    var task = io.async(Echo.run, .{&echo});
    defer _ = task.cancel(io);

    const client = try Client.create(std.testing.allocator, io, server.address());
    defer client.deinit();

    const header = FrameHeader{ .stream_id = 99 };
    try client.sendFrame(header, "hello wt");
    var frame = try client.receiveFrame();
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.data, std.enums.fromInt(Kind, frame.header.kind).?);
    try std.testing.expectEqual(@as(u32, 99), frame.header.stream_id);
    try std.testing.expectEqualStrings("hello wt", frame.payload);

    task.await(io);
    if (echo.err) |err| return err;
}

test "transport: WebTransport datagram payload is bounded" {
    const header = FrameHeader{};
    const too_large = [_]u8{0} ** (max_payload_bytes + 1);
    try std.testing.expectError(error.FrameTooLarge, encodeDatagram(std.testing.allocator, header, &too_large));
}
