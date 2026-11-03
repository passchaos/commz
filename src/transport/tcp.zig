//! TCP transport adapter built on `netz` + `zio`'s `std.Io`.
//!
//! `netz` owns TCP connection establishment/listening and the I/O runtime. This
//! module owns commz framing (magic/version/kind/stream id/length) and bounded
//! frame validation. QUIC/HTTP2/3/WebTransport adapters are not implemented yet.

const std = @import("std");
const netz = @import("netz");
const compression = @import("compression.zig");

pub const frame_magic: u32 = 0x434D_5A54; // "CMZT"
pub const frame_version: u16 = 1;
pub const frame_header_bytes: usize = 32;
pub const max_frame_bytes: usize = 1 << 20;

/// Set when the transmitted payload is LZ4-frame compressed.
pub const flag_compressed: u32 = 1 << 0;

pub const Kind = enum(u16) {
    data = 0,
    control = 1,
    heartbeat = 2,
    close = 3,
};

pub const FrameHeader = extern struct {
    magic: u32 = frame_magic,
    version: u16 = frame_version,
    kind: u16 = @intFromEnum(Kind.data),
    stream_id: u32 = 0,
    flags: u32 = 0,
    payload_len: u32 = 0,
    _pad0: u32 = 0,
    sequence: u64 = 0,

    pub fn validate(self: *const FrameHeader) !void {
        if (self.magic != frame_magic) return error.InvalidMagic;
        if (self.version != frame_version) return error.VersionMismatch;
        if (std.enums.fromInt(Kind, self.kind) == null) return error.InvalidKind;
        if (self.payload_len > max_frame_bytes) return error.FrameTooLarge;
    }
};

pub const Frame = struct {
    header: FrameHeader,
    payload: []u8,

    pub fn deinit(self: *Frame, allocator: std.mem.Allocator) void {
        allocator.free(self.payload);
        self.payload = &.{};
    }
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, bind_address: std.Io.net.IpAddress) !Server {
        return .{
            .allocator = allocator,
            .io = io,
            .listener = try netz.runtime.listenTcp(io, bind_address, .{}),
        };
    }

    pub fn deinit(self: *Server) void {
        self.listener.deinit(self.io);
    }

    pub fn address(self: *const Server) std.Io.net.IpAddress {
        return self.listener.socket.address;
    }

    pub fn accept(self: *Server) !*Connection {
        const stream = try self.listener.accept(self.io);
        return Connection.create(self.allocator, self.io, stream);
    }
};

pub const Connection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    reader_buffer: [4096]u8 = undefined,
    writer_buffer: [4096]u8 = undefined,
    reader: std.Io.net.Stream.Reader = undefined,
    writer: std.Io.net.Stream.Writer = undefined,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream) !*Connection {
        const connection = try allocator.create(Connection);
        connection.* = .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
        };
        connection.reader = std.Io.net.Stream.Reader.init(stream, io, &connection.reader_buffer);
        connection.writer = std.Io.net.Stream.Writer.init(stream, io, &connection.writer_buffer);
        return connection;
    }

    pub fn deinit(self: *Connection) void {
        self.stream.close(self.io);
        self.allocator.destroy(self);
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
        try self.writer.interface.writeAll(std.mem.asBytes(&header));
        try self.writer.interface.writeAll(transmitted);
        try self.writer.interface.flush();
    }

    pub fn receive(self: *Connection) !Frame {
        var header_bytes: [frame_header_bytes]u8 = undefined;
        try self.reader.interface.readSliceAll(&header_bytes);
        var header = std.mem.bytesToValue(FrameHeader, &header_bytes);
        try header.validate();

        const transmitted = try self.allocator.alloc(u8, header.payload_len);
        self.reader.interface.readSliceAll(transmitted) catch |err| {
            self.allocator.free(transmitted);
            return err;
        };

        if (header.flags & flag_compressed != 0) {
            const payload = compression.decompress(self.allocator, transmitted, max_frame_bytes) catch |err| {
                self.allocator.free(transmitted);
                return switch (err) {
                    error.OutputTooLarge => error.FrameTooLarge,
                    else => err,
                };
            };
            self.allocator.free(transmitted);
            header.payload_len = @intCast(payload.len);
            header.flags &= ~flag_compressed;
            return .{ .header = header, .payload = payload };
        }

        return .{ .header = header, .payload = transmitted };
    }
};

pub fn connect(
    allocator: std.mem.Allocator,
    io: std.Io,
    address: std.Io.net.IpAddress,
    timeout_ns: ?u64,
) !*Connection {
    const timeout: ?std.Io.Duration = if (timeout_ns) |ns|
        std.Io.Duration.fromNanoseconds(@intCast(ns))
    else
        null;
    const stream = try netz.stream.connect.ip(io, address, timeout);
    return Connection.create(allocator, io, stream);
}

test "transport: TCP loopback frame round trip" {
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
            const connection = try self.server.accept();
            defer connection.deinit();
            var frame = try connection.receive();
            defer frame.deinit(connection.allocator);
            try connection.send(.data, frame.header.stream_id, frame.payload);
        }
    };
    var echo = Echo{ .server = &server };
    var task = io.async(Echo.run, .{&echo});
    defer _ = task.cancel(io);

    const connection = try connect(std.testing.allocator, io, server.address(), 2_000_000_000);
    defer connection.deinit();

    const payload = "commz tcp payload " ** 300;
    try connection.send(.data, 42, payload);
    var frame = try connection.receive();
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.data, std.enums.fromInt(Kind, frame.header.kind).?);
    try std.testing.expectEqual(@as(u32, 42), frame.header.stream_id);
    try std.testing.expectEqualStrings(payload, frame.payload);
    try std.testing.expectEqual(@as(u32, payload.len), frame.header.payload_len);
    try std.testing.expectEqual(@as(u32, 0), frame.header.flags & flag_compressed);

    task.await(io);
    if (echo.err) |err| return err;
}

test "transport: hostile frame headers are rejected" {
    var header = FrameHeader{ .payload_len = 8 };
    try header.validate();
    header.magic = 0;
    try std.testing.expectError(error.InvalidMagic, header.validate());
    header.magic = frame_magic;
    header.version = 99;
    try std.testing.expectError(error.VersionMismatch, header.validate());
    header.version = frame_version;
    header.kind = 99;
    try std.testing.expectError(error.InvalidKind, header.validate());
    header.kind = @intFromEnum(Kind.data);
    header.payload_len = max_frame_bytes + 1;
    try std.testing.expectError(error.FrameTooLarge, header.validate());
}
