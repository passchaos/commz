//! RPC integration with a boltha Arrow IPC stream payload.

const std = @import("std");
const boltha = @import("boltha");
const commz = @import("commz");

const methods = [_]commz.rpc.service.Method{.{ .id = 1, .name = "arrow" }};
const descriptor = commz.rpc.service.Service{
    .name = "arrow",
    .interface_id = 3,
    .methods = &methods,
};

fn makeBatch(allocator: std.mem.Allocator, value: i32) !boltha.arrow.RecordBatch {
    var field = try boltha.arrow.Field.init(allocator, "value", .{ .int = .{ .bit_width = 32, .signed = true } }, true);
    defer field.deinit(allocator);
    const schema = try boltha.arrow.Schema.init(allocator, &.{field});
    const columns = try allocator.alloc(boltha.arrow.AnyArray, 1);
    columns[0] = .{ .int32 = try boltha.arrow.PrimitiveArray(i32).fromOptionalSlice(allocator, &.{value}, 0) };
    return boltha.arrow.RecordBatch.initOwned(schema, columns);
}

fn makeStream(allocator: std.mem.Allocator, value: i32) ![]u8 {
    var batch = try makeBatch(allocator, value);
    defer batch.deinit(allocator);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var writer = boltha.arrow.ipc.BolthaRecordBatchStreamWriter.init(allocator, &bytes);
    try writer.write(&.{batch});
    return bytes.toOwnedSlice(allocator);
}

fn handler(
    ctx: ?*anyopaque,
    call: *commz.rpc.CallContext,
    request: []const u8,
    replies: *commz.rpc.ReplySink,
) !void {
    _ = ctx;
    _ = call;
    if (request.len < 8 or !std.mem.eql(u8, request[0..4], &.{ 0xff, 0xff, 0xff, 0xff })) {
        return error.InvalidArrowStream;
    }
    const reply = try makeStream(std.testing.allocator, 42);
    defer std.testing.allocator.free(reply);
    try replies.sendFinal(reply);
}

const handlers = [_]commz.rpc.HandlerEntry{.{ .method = methods[0], .handler = handler }};

test "rpc: Arrow IPC stream payload round trip" {
    const server = try commz.rpc.Server.create(std.testing.allocator, descriptor, &handlers, null, .{
        .block_size = 4096,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer server.deinit();
    const client = try commz.rpc.Client.initFromServer(std.testing.allocator, server, .{
        .codec = .arrow,
        .timeout_ns = 1_000_000,
    });
    defer client.deinit();

    const request = try makeStream(std.testing.allocator, 41);
    defer std.testing.allocator.free(request);
    try commz.rpc.codec.validate(.arrow, request);
    try std.testing.expectError(
        error.InvalidPayload,
        commz.rpc.codec.validate(.arrow, &.{ 0xff, 0xff, 0xff, 0xff, 0, 0 }),
    );
    const id = try client.sendRequest(1, request, false);
    _ = try server.serveOnce(1_000_000);

    var reply_bytes: [8192]u8 = undefined;
    const result = try client.receiveReply(id, &reply_bytes, 1_000_000);
    try std.testing.expectEqual(commz.rpc.wire.Status.ok, result.status);
    try std.testing.expect(std.mem.eql(u8, reply_bytes[0..4], &.{ 0xff, 0xff, 0xff, 0xff }));
}
