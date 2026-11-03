//! RPC integration with a boltha Parquet payload. This exercises large-data
//! payload transport through the same local RPC path.

const std = @import("std");
const boltha = @import("boltha");
const commz = @import("commz");

const methods = [_]commz.rpc.service.Method{.{ .id = 1, .name = "bump" }};
const descriptor = commz.rpc.service.Service{
    .name = "parquet",
    .interface_id = 2,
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

fn makeParquet(allocator: std.mem.Allocator, value: i32) ![]u8 {
    var batch = try makeBatch(allocator, value);
    defer batch.deinit(allocator);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try boltha.parquet.simple.writeRecordBatchWithCodec(allocator, &bytes, batch, .uncompressed);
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
    var batch = try boltha.parquet.simple.readRecordBatch(std.testing.allocator, request);
    defer batch.deinit(std.testing.allocator);
    const value = batch.columns[0].int32.value(0) orelse return error.MissingValue;
    const reply = try makeParquet(std.testing.allocator, value + 1);
    defer std.testing.allocator.free(reply);
    try replies.sendFinal(reply);
}

const handlers = [_]commz.rpc.HandlerEntry{.{ .method = methods[0], .handler = handler }};

test "rpc: Parquet payload round trip" {
    const server = try commz.rpc.Server.create(std.testing.allocator, descriptor, &handlers, null, .{
        .block_size = 4096,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer server.deinit();
    const client = try commz.rpc.Client.initFromServer(std.testing.allocator, server, .{
        .codec = .parquet,
        .timeout_ns = 1_000_000,
    });
    defer client.deinit();

    const request = try makeParquet(std.testing.allocator, 41);
    defer std.testing.allocator.free(request);
    const id = try client.sendRequest(1, request, false);
    _ = try server.serveOnce(1_000_000);

    var reply_bytes: [4096]u8 = undefined;
    const result = try client.receiveReply(id, &reply_bytes, 1_000_000);
    try std.testing.expectEqual(commz.rpc.wire.Status.ok, result.status);

    var batch = try boltha.parquet.simple.readRecordBatch(std.testing.allocator, reply_bytes[0..result.written]);
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?i32, 42), batch.columns[0].int32.value(0));
}
