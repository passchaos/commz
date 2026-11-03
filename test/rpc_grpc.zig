//! gRPC unary integration with the generated pbz `Ping` schema.

const std = @import("std");
const netz = @import("netz");
const commz = @import("commz");
const pbz = @import("pbz");
const ping_proto = @import("ping_proto");

fn handle(ctx: ?*anyopaque, path: []const u8, payload: []const u8, allocator: std.mem.Allocator) ![]u8 {
    _ = ctx;
    _ = path;
    var message = try ping_proto.commz.Ping.decodeOwnedInitialized(allocator, payload);
    defer message.deinit(allocator);
    message.value += 1;
    return message.encodeInitialized(allocator);
}

test "rpc: gRPC typed protobuf unary round trip" {
    var backend = try netz.runtime.Backend.init(std.testing.allocator);
    defer backend.deinit();
    const io = backend.io();

    var server = try commz.rpc.grpc.Server.init(
        std.testing.allocator,
        io,
        .{ .ip4 = .loopback(0) },
        handle,
        null,
    );
    defer server.deinit();

    const Runner = struct {
        server: *commz.rpc.grpc.Server,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.server.serveOnce() catch |err| {
                self.err = err;
            };
        }
    };
    var runner = Runner{ .server = &server };
    var task = io.async(Runner.run, .{&runner});
    defer _ = task.cancel(io);

    var client = try commz.rpc.grpc.Client.connect(std.testing.allocator, io, server.address());
    defer client.deinit();

    var message = ping_proto.commz.Ping.init();
    defer message.deinit(std.testing.allocator);
    message.value = 41;
    message.text = "grpc ping";
    const request = try message.encodeInitialized(std.testing.allocator);
    defer std.testing.allocator.free(request);

    const reply_bytes = try client.unaryCall("/commz.Ping/Unary", request);
    defer std.testing.allocator.free(reply_bytes);
    var reply = try ping_proto.commz.Ping.decodeOwnedInitialized(std.testing.allocator, reply_bytes);
    defer reply.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 42), reply.value);
    try std.testing.expectEqualStrings("grpc ping", reply.text);

    task.await(io);
    if (runner.err) |err| return err;
}
