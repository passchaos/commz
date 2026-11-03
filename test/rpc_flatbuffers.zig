//! RPC integration with a generated FlatBuffers schema (`schemas/ping.fbs`).

const std = @import("std");
const fbz = @import("fbz");
const commz = @import("commz");
const ping_fbs = @import("ping_fbs");

const methods = [_]commz.rpc.service.Method{.{ .id = 1, .name = "ping" }};
const descriptor = commz.rpc.service.Service{
    .name = "flatbuffers",
    .interface_id = 4,
    .methods = &methods,
};

fn handler(
    ctx: ?*anyopaque,
    call: *commz.rpc.CallContext,
    request: []const u8,
    replies: *commz.rpc.ReplySink,
) !void {
    _ = ctx;
    _ = call;
    const ping = try ping_fbs.getRoot(request);
    var builder = fbz.Builder.init(std.testing.allocator);
    defer builder.deinit();
    const text_value = (try ping.text()) orelse fbz.String{ .bytes = "" };
    const text = try builder.createString(text_value.bytes);
    const reply = try ping_fbs.CreatePing(&builder, .{
        .value = (try ping.value()) + 1,
        .text = text,
    });
    try builder.finish(reply, .{});
    try replies.sendFinal(builder.bytes());
}

const handlers = [_]commz.rpc.HandlerEntry{.{ .method = methods[0], .handler = handler }};

test "rpc: generated FlatBuffers schema round trip" {
    const server = try commz.rpc.Server.create(std.testing.allocator, descriptor, &handlers, null, .{
        .block_size = 1024,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer server.deinit();
    const client = try commz.rpc.Client.initFromServer(std.testing.allocator, server, .{
        .codec = .flatbuffers,
        .timeout_ns = 1_000_000,
    });
    defer client.deinit();

    var builder = fbz.Builder.init(std.testing.allocator);
    defer builder.deinit();
    const text = try builder.createString("ping");
    const request = try ping_fbs.CreatePing(&builder, .{ .value = 41, .text = text });
    try builder.finish(request, .{});

    const id = try client.sendRequest(1, builder.bytes(), false);
    _ = try server.serveOnce(1_000_000);

    var reply_bytes: [256]u8 = undefined;
    const result = try client.receiveReply(id, &reply_bytes, 1_000_000);
    try std.testing.expectEqual(commz.rpc.wire.Status.ok, result.status);

    const reply = try ping_fbs.getRoot(reply_bytes[0..result.written]);
    try std.testing.expectEqual(@as(u32, 42), try reply.value());
    try std.testing.expect((try reply.text()) != null);
    try std.testing.expectEqualStrings("ping", (try reply.text()).?.bytes);
}
