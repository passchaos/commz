//! gRPC unary adapter over `netz`'s HTTP/2 + gRPC runtime.
//!
//! Payloads are opaque protobuf bytes; typed encode/decode is done by generated
//! pbz code in the handler/client. One connection serves one unary call in this
//! MVP adapter.

const std = @import("std");
const netz = @import("netz");

pub const Handler = *const fn (
    ctx: ?*anyopaque,
    path: []const u8,
    payload: []const u8,
    allocator: std.mem.Allocator,
) anyerror![]u8;

pub const max_message_bytes: usize = 1 << 20;

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    inner: netz.http2.runtime.Server,
    handler: Handler,
    context: ?*anyopaque,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        bind_address: std.Io.net.IpAddress,
        handler: Handler,
        context: ?*anyopaque,
    ) !Server {
        return .{
            .allocator = allocator,
            .io = io,
            .inner = try netz.http2.runtime.Server.listen(allocator, io, bind_address, .{}),
            .handler = handler,
            .context = context,
        };
    }

    pub fn deinit(self: *Server) void {
        self.inner.deinit();
    }

    pub fn address(self: *const Server) std.Io.net.IpAddress {
        return self.inner.address();
    }

    pub fn serveOnce(self: *Server) !void {
        var connection = try self.inner.accept();
        defer connection.close();
        var request = try connection.readRequest();
        defer request.deinit(self.allocator);
        var call = try netz.grpc.parseUnaryRequest(self.allocator, &request, max_message_bytes);
        defer call.deinit();

        const reply = try self.handler(self.context, call.path, call.message.payload, self.allocator);
        defer self.allocator.free(reply);
        try netz.grpc.writeUnaryResponse(&connection, self.allocator, call.stream_id, .{ .message = reply });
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

    /// Returns an owned protobuf payload. Caller frees it with `allocator`.
    pub fn unaryCall(self: *Client, path: []const u8, message: []const u8) ![]u8 {
        var response = try netz.grpc.unaryCall(&self.inner, self.allocator, .{
            .path = path,
            .message = message,
        });
        defer response.deinit();
        if (response.status != .ok) return error.GrpcStatus;
        const reply = response.message orelse return error.EmptyGrpcResponse;
        return self.allocator.dupe(u8, reply.payload);
    }
};

test "rpc: gRPC opaque payload round trip" {
    var backend = try netz.runtime.Backend.init(std.testing.allocator);
    defer backend.deinit();
    const io = backend.io();

    const Echo = struct {
        err: ?anyerror = null,

        fn handle(ctx: ?*anyopaque, path: []const u8, payload: []const u8, allocator: std.mem.Allocator) ![]u8 {
            _ = ctx;
            _ = path;
            return allocator.dupe(u8, payload);
        }

        fn run(self: *@This(), server: *Server) void {
            server.serveOnce() catch |err| {
                self.err = err;
            };
        }
    };
    var echo = Echo{};
    var server = try Server.init(std.testing.allocator, io, .{ .ip4 = .loopback(0) }, Echo.handle, null);
    defer server.deinit();
    var task = io.async(Echo.run, .{ &echo, &server });
    defer _ = task.cancel(io);

    var client = try Client.connect(std.testing.allocator, io, server.address());
    defer client.deinit();

    const reply = try client.unaryCall("/commz.Echo/Unary", "grpc payload");
    defer std.testing.allocator.free(reply);
    try std.testing.expectEqualStrings("grpc payload", reply);

    task.await(io);
    if (echo.err) |err| return err;
}
