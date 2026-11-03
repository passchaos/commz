//! Payload codec validation for RPC. The transport stays schema-agnostic; this
//! layer verifies that a Cap'n Proto or FlatBuffers payload is structurally
//! sound before a handler sees it.

const std = @import("std");
const cpz = @import("cpz");
const fbz = @import("fbz");
const boltha = @import("boltha");
const wire = @import("wire.zig");

pub const Error = error{
    InvalidPayload,
    UnsupportedCodec,
};

pub fn validate(codec: wire.Codec, bytes: []const u8) Error!void {
    switch (codec) {
        .raw => {},
        .capnp => {
            var owned = cpz.OwnedMessageReader.initFlat(
                std.heap.page_allocator,
                bytes,
                .{},
            ) catch return error.InvalidPayload;
            defer owned.deinit(std.heap.page_allocator);
            _ = owned.validate() catch return error.InvalidPayload;
        },
        .flatbuffers => {
            var verifier = fbz.Verifier.init(bytes, .{});
            _ = verifier.verifyRoot() catch return error.InvalidPayload;
        },
        .protobuf => {
            // Protobuf payloads are schema-typed; structural validation happens
            // in generated pbz decode code inside the handler.
        },
        .parquet => {
            var batch = boltha.parquet.simple.readRecordBatch(std.heap.page_allocator, bytes) catch
                return error.InvalidPayload;
            batch.deinit(std.heap.page_allocator);
        },
    }
}

test "codec: raw payloads pass and malformed structured payloads fail" {
    try validate(.raw, "anything");
    try std.testing.expectError(error.InvalidPayload, validate(.capnp, "not capnp"));
    try std.testing.expectError(error.InvalidPayload, validate(.flatbuffers, "not flatbuffers"));
    try std.testing.expectError(error.InvalidPayload, validate(.capnp, ""));
}

test "codec: a real Cap'n Proto flat message validates" {
    var builder = try cpz.MessageBuilder.init(std.testing.allocator, .{ .first_segment_words = 16 });
    defer builder.deinit();
    const root = try builder.initRoot(.{ .data_words = 1, .pointer_count = 0 });
    try root.setUInt32(0, 7, 0);
    const flat = try builder.toFlatBytes();
    defer std.testing.allocator.free(flat);
    try validate(.capnp, flat);
}
