//! Local RPC wire records. The request/reply header lives in the block
//! header's 32-byte metadata scratch area, not in the payload, so the handoff
//! cache line already carries the RPC metadata. The payload region is exactly
//! the application payload.
//!
//! The mainline scope is request/reply only. Streaming, cancel and capability
//! are deferred; their fields are intentionally absent from this header.

const std = @import("std");

pub const request_magic: u32 = 0x5251_5031; // "RQP1"
pub const reply_magic: u32 = 0x5250_5231; // "RPR1"
pub const version: u16 = 1;
pub const header_bytes: usize = 32;
/// Size of the block-header metadata scratch area used by the RPC header.
pub const metadata_bytes: usize = 32;

pub const Codec = enum(u8) {
    raw = 0,
    capnp = 1,
    flatbuffers = 2,
    /// Deferred codecs are kept as tags so hostile/old payloads fail with
    /// `UnsupportedCodec` instead of being misread.
    protobuf = 3,
    parquet = 4,
    arrow = 5,
};

pub const RequestFlags = struct {
    /// The client does not wait for a reply. The server still dispatches the
    /// handler, but a reply is neither expected nor sent.
    pub const no_reply: u16 = 1 << 0;
};

pub const ReplyFlags = struct {
    pub const error_reply: u16 = 1 << 0;
    /// The reply is one chunk of a streamed response; the client should keep
    /// receiving for the same request id.
    pub const stream_chunk: u16 = 1 << 1;
    /// The reply is the last one for the request. Legacy replies with flags 0
    /// are also treated as final.
    pub const final_reply: u16 = 1 << 2;
};

pub const Status = enum(u16) {
    ok = 0,
    invalid_request = 1,
    method_not_found = 2,
    handler_error = 4,
    deadline_exceeded = 6,
    overloaded = 7,
    codec_invalid = 8,

    pub fn isError(self: Status) bool {
        return self != .ok;
    }
};

/// Request metadata. The application payload length is the loan length, so it
/// is not duplicated here.
pub const RequestHeader = extern struct {
    magic: u32 = request_magic,
    version: u16 = version,
    flags: u16 = 0,
    request_id: u64 = 0,
    method_id: u32 = 0,
    codec: u8 = @intFromEnum(Codec.raw),
    _pad0: u8 = 0,
    _pad1: u16 = 0,
    deadline_ns: u64 = 0,

    pub fn codecValue(self: *const RequestHeader) !Codec {
        return std.enums.fromInt(Codec, self.codec) orelse error.InvalidCodec;
    }

    pub fn validate(self: *const RequestHeader, payload_bytes: usize) !void {
        _ = payload_bytes;
        if (self.magic != request_magic) return error.InvalidMagic;
        if (self.version != version) return error.VersionMismatch;
        _ = try self.codecValue();
    }
};

pub const ReplyHeader = extern struct {
    magic: u32 = reply_magic,
    version: u16 = version,
    flags: u16 = 0,
    request_id: u64 = 0,
    status: u16 = @intFromEnum(Status.ok),
    codec: u8 = @intFromEnum(Codec.raw),
    _pad0: u8 = 0,
    method_id: u32 = 0,
    payload_len: u32 = 0,
    _pad1: u32 = 0,

    pub fn statusValue(self: *const ReplyHeader) Status {
        return std.enums.fromInt(Status, self.status) orelse .handler_error;
    }

    pub fn codecValue(self: *const ReplyHeader) !Codec {
        return std.enums.fromInt(Codec, self.codec) orelse error.InvalidCodec;
    }

    /// A reply is final unless it is explicitly marked as a stream chunk.
    pub fn isFinal(self: *const ReplyHeader) bool {
        return self.flags & ReplyFlags.stream_chunk == 0;
    }

    pub fn isChunk(self: *const ReplyHeader) bool {
        return self.flags & ReplyFlags.stream_chunk != 0;
    }

    pub fn validate(self: *const ReplyHeader, payload_bytes: usize) !void {
        if (self.magic != reply_magic) return error.InvalidMagic;
        if (self.version != version) return error.VersionMismatch;
        if (self.payload_len != payload_bytes) return error.PayloadLengthMismatch;
        _ = try self.codecValue();
    }
};

comptime {
    std.debug.assert(@sizeOf(RequestHeader) == header_bytes);
    std.debug.assert(@sizeOf(ReplyHeader) == header_bytes);
    std.debug.assert(header_bytes == metadata_bytes);
    std.debug.assert(@offsetOf(RequestHeader, "request_id") == 8);
    std.debug.assert(@offsetOf(ReplyHeader, "request_id") == 8);
}

test "wire: header layout is fixed" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(RequestHeader));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(ReplyHeader));
}

test "wire: hostile headers are rejected" {
    var request = RequestHeader{};
    try request.validate(0);
    request.magic = 0;
    try std.testing.expectError(error.InvalidMagic, request.validate(0));
    request = .{};
    request.codec = 99;
    try std.testing.expectError(error.InvalidCodec, request.validate(0));

    var reply = ReplyHeader{ .payload_len = 4 };
    try reply.validate(4);
    reply.payload_len = 3;
    try std.testing.expectError(error.PayloadLengthMismatch, reply.validate(4));
    reply = .{ .payload_len = 4 };
    reply.magic = 0;
    try std.testing.expectError(error.InvalidMagic, reply.validate(4));
}
