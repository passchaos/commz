//! HTTP/2 (h2c) frame transport built on `netz`'s HTTP/2 runtime.
//!
//! Each commz frame is sent as the body of one POST request and echoed in the
//! response body. This is a request/response adapter, not a persistent stream;
//! QUIC/HTTP3/WebTransport remain separate backends.

const std = @import("std");
const netz = @import("netz");
const tcp = @import("tcp.zig");
const compression = @import("compression.zig");

pub const Frame = tcp.Frame;
pub const FrameHeader = tcp.FrameHeader;
pub const Kind = tcp.Kind;
pub const frame_header_bytes = tcp.frame_header_bytes;
pub const max_frame_bytes = tcp.max_frame_bytes;

pub const path = "/commz/frame";

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    inner: netz.http2.runtime.Server,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, bind_address: std.Io.net.IpAddress) !Server {
        return .{
            .allocator = allocator,
            .io = io,
            .inner = try netz.http2.runtime.Server.listen(allocator, io, bind_address, .{}),
        };
    }

    pub fn deinit(self: *Server) void {
        self.inner.deinit();
    }

    pub fn address(self: *const Server) std.Io.net.IpAddress {
        return self.inner.address();
    }

    pub fn accept(self: *Server) !Connection {
        const inner = try self.inner.accept();
        return .{
            .allocator = self.allocator,
            .io = self.io,
            .inner = inner,
        };
    }
};

pub const Connection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    inner: netz.http2.runtime.Connection,

    pub fn deinit(self: *Connection) void {
        self.inner.close();
    }

    pub const ReceivedFrame = struct {
        stream_id: u31,
        frame: Frame,

        pub fn deinit(self: *ReceivedFrame, allocator: std.mem.Allocator) void {
            self.frame.deinit(allocator);
        }
    };

    pub fn readFrame(self: *Connection) !ReceivedFrame {
        var request = try self.inner.readRequest();
        defer request.deinit(self.allocator);
        return .{
            .stream_id = request.stream_id,
            .frame = try decodeBody(self.allocator, request.body),
        };
    }

    pub fn writeFrame(self: *Connection, stream_id: u31, frame_header: FrameHeader, payload: []const u8) !void {
        const body = try encodeBody(self.allocator, frame_header, payload);
        defer self.allocator.free(body);
        try self.inner.writeResponse(stream_id, .{ .status = 200, .body = body });
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    inner: netz.http2.runtime.Connection,

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, address: std.Io.net.IpAddress) !Client {
        return .{
            .allocator = allocator,
            .io = io,
            .inner = try netz.http2.runtime.Client.connect(allocator, io, address, .{}),
        };
    }

    pub fn deinit(self: *Client) void {
        self.inner.close();
    }

    pub fn requestFrame(self: *Client, frame_header: FrameHeader, payload: []const u8) !Frame {
        const body = try encodeBody(self.allocator, frame_header, payload);
        defer self.allocator.free(body);
        var response = try self.inner.request(.{
            .method = "POST",
            .path = path,
            .body = body,
        });
        defer response.deinit(self.allocator);
        if (response.status != 200) return error.HttpStatus;
        return decodeBody(self.allocator, response.body);
    }
};

pub fn encodeBody(allocator: std.mem.Allocator, header: FrameHeader, payload: []const u8) ![]u8 {
    if (payload.len > max_frame_bytes) return error.FrameTooLarge;
    var transmitted = payload;
    var compressed: ?[]u8 = null;
    defer if (compressed) |bytes| allocator.free(bytes);
    compressed = try compression.compress(allocator, payload);
    if (compressed) |bytes| transmitted = bytes;

    var copy = header;
    if (compressed != null) copy.flags |= tcp.flag_compressed;
    copy.payload_len = @intCast(transmitted.len);
    const body = try allocator.alloc(u8, frame_header_bytes + transmitted.len);
    @memcpy(body[0..frame_header_bytes], std.mem.asBytes(&copy));
    @memcpy(body[frame_header_bytes..], transmitted);
    return body;
}

pub fn decodeBody(allocator: std.mem.Allocator, body: []const u8) !Frame {
    if (body.len < frame_header_bytes) return error.TruncatedFrame;
    const header = std.mem.bytesToValue(FrameHeader, body[0..frame_header_bytes]);
    try header.validate();
    if (header.payload_len != body.len - frame_header_bytes) return error.FrameLengthMismatch;

    if (header.flags & tcp.flag_compressed != 0) {
        const payload = try compression.decompress(allocator, body[frame_header_bytes..], max_frame_bytes);
        var logical = header;
        logical.payload_len = @intCast(payload.len);
        logical.flags &= ~tcp.flag_compressed;
        return .{ .header = logical, .payload = payload };
    }

    const payload = try allocator.dupe(u8, body[frame_header_bytes..]);
    return .{ .header = header, .payload = payload };
}

test "transport: HTTP/2 loopback frame round trip" {
    var backend = try netz.runtime.Backend.init(std.testing.allocator);
    defer backend.deinit();
    const io = backend.io();

    var server = try Server.init(std.testing.allocator, io, .{ .ip4 = .loopback(0) });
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
    var echo = Echo{ .server = &server };
    var task = io.async(Echo.run, .{&echo});
    defer _ = task.cancel(io);

    var client = try Client.connect(std.testing.allocator, io, server.address());
    defer client.deinit();

    const header = FrameHeader{ .stream_id = 77 };
    var frame = try client.requestFrame(header, "hello h2");
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.data, std.enums.fromInt(Kind, frame.header.kind).?);
    try std.testing.expectEqual(@as(u32, 77), frame.header.stream_id);
    try std.testing.expectEqualStrings("hello h2", frame.payload);

    task.await(io);
    if (echo.err) |err| return err;
}

test "transport: HTTP/2 frame decoding is bounded" {
    try std.testing.expectError(error.TruncatedFrame, decodeBody(std.testing.allocator, "short"));
    var header = FrameHeader{ .payload_len = 4 };
    try std.testing.expectError(error.FrameLengthMismatch, decodeBody(std.testing.allocator, std.mem.asBytes(&header)));
}

test "transport: HTTP/2 body compression round trip" {
    const payload = "commz repeatable payload " ** 200;
    const body = try encodeBody(std.testing.allocator, .{}, payload);
    defer std.testing.allocator.free(body);
    try std.testing.expect(body.len < frame_header_bytes + payload.len);

    var frame = try decodeBody(std.testing.allocator, body);
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(payload, frame.payload);
    try std.testing.expectEqual(@as(u32, payload.len), frame.header.payload_len);
    try std.testing.expectEqual(@as(u32, 0), frame.header.flags & tcp.flag_compressed);
}
