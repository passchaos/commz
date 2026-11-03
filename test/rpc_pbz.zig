//! RPC integration with a generated protobuf schema (`schemas/ping.proto`).
//! The generated module is produced by protoc + protoc-gen-pbz at build time.

const std = @import("std");
const pbz = @import("pbz");
const commz = @import("commz");
const ping_proto = @import("ping_proto");

const methods = [_]commz.rpc.service.Method{.{ .id = 1, .name = "ping" }};
const descriptor = commz.rpc.service.Service{
    .name = "protobuf",
    .interface_id = 1,
    .methods = &methods,
};

fn pingHandler(
    ctx: ?*anyopaque,
    call: *commz.rpc.CallContext,
    request: []const u8,
    replies: *commz.rpc.ReplySink,
) !void {
    _ = ctx;
    _ = call;
    var message = try ping_proto.commz.Ping.decodeOwnedInitialized(std.testing.allocator, request);
    defer message.deinit(std.testing.allocator);
    message.value += 1;
    const bytes = try message.encodeInitialized(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try replies.sendFinal(bytes);
}

const handlers = [_]commz.rpc.HandlerEntry{.{ .method = methods[0], .handler = pingHandler }};

test "rpc: generated protobuf schema round trip" {
    const server = try commz.rpc.Server.create(std.testing.allocator, descriptor, &handlers, null, .{
        .block_size = 1024,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer server.deinit();
    const client = try commz.rpc.Client.initFromServer(std.testing.allocator, server, .{
        .codec = .protobuf,
        .timeout_ns = 1_000_000,
    });
    defer client.deinit();

    var message = ping_proto.commz.Ping.init();
    defer message.deinit(std.testing.allocator);
    message.value = 41;
    message.text = "ping";
    const request_bytes = try message.encodeInitialized(std.testing.allocator);
    defer std.testing.allocator.free(request_bytes);

    const id = try client.sendRequest(1, request_bytes, false);
    _ = try server.serveOnce(1_000_000);

    var reply_bytes: [256]u8 = undefined;
    const result = try client.receiveReply(id, &reply_bytes, 1_000_000);
    try std.testing.expectEqual(commz.rpc.wire.Status.ok, result.status);

    var reply = try ping_proto.commz.Ping.decodeOwnedInitialized(std.testing.allocator, reply_bytes[0..result.written]);
    defer reply.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 42), reply.value);
    try std.testing.expectEqualStrings("ping", reply.text);
}
