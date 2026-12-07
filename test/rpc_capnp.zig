//! RPC integration with a generated Cap'n Proto schema (`schemas/ping.capnp`).
//! The generated module is produced by cpz's `cpzc` at build time.

const std = @import("std");
const cpz = @import("cpz");
const commz = @import("commz");
const ping_schema = @import("ping_schema");

const methods = [_]commz.rpc.service.Method{.{ .id = 1, .name = "ping" }};
const descriptor = commz.rpc.service.Service{
    .name = "capnp",
    .interface_id = 0xc0ffee,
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
    var reader = try cpz.OwnedMessageReader.initFlat(std.testing.allocator, request, .{});
    defer reader.deinit(std.testing.allocator);
    const ping = try ping_schema.Ping.getRoot(&reader.reader);

    var builder = try cpz.MessageBuilder.init(std.testing.allocator, .{ .first_segment_words = 16 });
    defer builder.deinit();
    const reply = try ping_schema.Ping.initRootTyped(&builder);
    try reply.set_value(ping.value() + 1);
    try reply.set_text(try ping.text());
    const flat = try builder.toFlatBytes();
    defer std.testing.allocator.free(flat);
    try replies.sendFinal(flat);
}

const handlers = [_]commz.rpc.HandlerEntry{.{ .method = methods[0], .handler = pingHandler }};

test "rpc: generated cpz schema round trip" {
    const codec_timeout_ns: u64 = std.time.ns_per_s;
    const server = try commz.rpc.Server.create(std.testing.allocator, descriptor, &handlers, null, .{
        .block_size = 1024,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer server.deinit();
    const client = try commz.rpc.Client.initFromServer(std.testing.allocator, server, .{
        .codec = .capnp,
        .timeout_ns = codec_timeout_ns,
    });
    defer client.deinit();

    var builder = try cpz.MessageBuilder.init(std.testing.allocator, .{ .first_segment_words = 16 });
    defer builder.deinit();
    const request = try ping_schema.Ping.initRootTyped(&builder);
    try request.set_value(41);
    try request.set_text("ping");
    const request_bytes = try builder.toFlatBytes();
    defer std.testing.allocator.free(request_bytes);

    const id = try client.sendRequest(1, request_bytes);
    _ = try server.serveOnce(codec_timeout_ns);

    var reply_bytes: [256]u8 = undefined;
    const result = try client.receiveReply(id, &reply_bytes, codec_timeout_ns);
    try std.testing.expectEqual(commz.rpc.wire.Status.ok, result.status);

    var reader = try cpz.OwnedMessageReader.initFlat(std.testing.allocator, reply_bytes[0..result.written], .{});
    defer reader.deinit(std.testing.allocator);
    const reply = try ping_schema.Ping.getRoot(&reader.reader);
    try std.testing.expectEqual(@as(u32, 42), reply.value());
    try std.testing.expectEqualStrings("ping", try reply.text());
}
