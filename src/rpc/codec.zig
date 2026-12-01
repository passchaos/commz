//! Payload codec validation for the minimal local RPC. The transport stays
//! schema-agnostic; this layer verifies that a Cap'n Proto payload is
//! structurally sound before a handler sees it.
//!
//! FlatBuffers, protobuf, Parquet and Arrow are deferred; they are rejected
//! explicitly instead of being passed through unchecked.

const std = @import("std");
const cpz = @import("cpz");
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
        .flatbuffers, .protobuf, .parquet, .arrow => return error.UnsupportedCodec,
    }
}

test "codec: raw payloads pass and malformed structured payloads fail" {
    try validate(.raw, "anything");
    try std.testing.expectError(error.InvalidPayload, validate(.capnp, "not capnp"));
    try std.testing.expectError(error.InvalidPayload, validate(.capnp, ""));
}

test "codec: deferred codecs are rejected" {
    try std.testing.expectError(error.UnsupportedCodec, validate(.flatbuffers, "x"));
    try std.testing.expectError(error.UnsupportedCodec, validate(.protobuf, "x"));
    try std.testing.expectError(error.UnsupportedCodec, validate(.parquet, "x"));
    try std.testing.expectError(error.UnsupportedCodec, validate(.arrow, "x"));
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
