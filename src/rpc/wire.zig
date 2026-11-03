//! Local RPC wire records. These headers live inside a shared-memory loan
//! payload, so they use the same explicit-layout discipline as `abi.zig`.

const std = @import("std");

pub const request_magic: u32 = 0x5251_5031; // "RQP1"
pub const reply_magic: u32 = 0x5250_5231; // "RPR1"
pub const version: u16 = 1;
pub const header_bytes: usize = 64;

pub const Codec = enum(u8) {
    raw = 0,
    capnp = 1,
    flatbuffers = 2,
    protobuf = 3,
    parquet = 4,
    arrow = 5,
};

pub const RequestFlags = struct {
    pub const cancel: u16 = 1 << 0;
    pub const streaming: u16 = 1 << 1;
    pub const no_reply: u16 = 1 << 2;
};

pub const ReplyFlags = struct {
    pub const more: u16 = 1 << 0;
    pub const final: u16 = 1 << 1;
    pub const error_reply: u16 = 1 << 2;
};

pub const Status = enum(u16) {
    ok = 0,
    invalid_request = 1,
    method_not_found = 2,
    capability_denied = 3,
    handler_error = 4,
    cancelled = 5,
    deadline_exceeded = 6,
    overloaded = 7,
    codec_invalid = 8,

    pub fn isError(self: Status) bool {
        return self != .ok;
    }
};

pub const RequestHeader = extern struct {
    magic: u32 = request_magic,
    version: u16 = version,
    flags: u16 = 0,
    method_id: u32 = 0,
    codec: u8 = @intFromEnum(Codec.raw),
    _pad0: u8 = 0,
    _pad1: u16 = 0,
    request_id: u64 = 0,
    deadline_ns: u64 = 0,
    capability_id: u64 = 0,
    payload_len: u64 = 0,
    _reserved: [16]u8 = [_]u8{0} ** 16,

    pub fn isCancel(self: *const RequestHeader) bool {
        return self.flags & RequestFlags.cancel != 0;
    }

    pub fn isStreaming(self: *const RequestHeader) bool {
        return self.flags & RequestFlags.streaming != 0;
    }

    pub fn codecValue(self: *const RequestHeader) !Codec {
        return std.enums.fromInt(Codec, self.codec) orelse error.InvalidCodec;
    }

    pub fn validate(self: *const RequestHeader, payload_bytes: usize) !void {
        if (self.magic != request_magic) return error.InvalidMagic;
        if (self.version != version) return error.VersionMismatch;
        if (self.payload_len != payload_bytes) return error.PayloadLengthMismatch;
        if (self.payload_len > std.math.maxInt(u32)) return error.PayloadTooLarge;
        _ = try self.codecValue();
        if (self.isCancel() and self.payload_len != 0) return error.InvalidCancel;
    }
};

pub const ReplyHeader = extern struct {
    magic: u32 = reply_magic,
    version: u16 = version,
    flags: u16 = 0,
    status: u16 = @intFromEnum(Status.ok),
    codec: u8 = @intFromEnum(Codec.raw),
    _pad0: u8 = 0,
    request_id: u64 = 0,
    method_id: u32 = 0,
    _pad1: u32 = 0,
    payload_len: u64 = 0,
    _reserved: [24]u8 = [_]u8{0} ** 24,

    pub fn isFinal(self: *const ReplyHeader) bool {
        return self.flags & ReplyFlags.final != 0;
    }

    pub fn isMore(self: *const ReplyHeader) bool {
        return self.flags & ReplyFlags.more != 0;
    }

    pub fn statusValue(self: *const ReplyHeader) Status {
        return std.enums.fromInt(Status, self.status) orelse .handler_error;
    }

    pub fn codecValue(self: *const ReplyHeader) !Codec {
        return std.enums.fromInt(Codec, self.codec) orelse error.InvalidCodec;
    }

    pub fn validate(self: *const ReplyHeader, payload_bytes: usize) !void {
        if (self.magic != reply_magic) return error.InvalidMagic;
        if (self.version != version) return error.VersionMismatch;
        if (self.payload_len != payload_bytes) return error.PayloadLengthMismatch;
        if (self.payload_len > std.math.maxInt(u32)) return error.PayloadTooLarge;
        _ = try self.codecValue();
    }
};

comptime {
    std.debug.assert(@sizeOf(RequestHeader) == header_bytes);
    std.debug.assert(@sizeOf(ReplyHeader) == header_bytes);
    std.debug.assert(@offsetOf(RequestHeader, "request_id") == 16);
    std.debug.assert(@offsetOf(ReplyHeader, "request_id") == 16);
}

test "wire: header layout is fixed" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(RequestHeader));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(ReplyHeader));
}

test "wire: hostile headers are rejected" {
    var request = RequestHeader{ .payload_len = 8 };
    try request.validate(8);
    request.payload_len = 7;
    try std.testing.expectError(error.PayloadLengthMismatch, request.validate(8));
    request.magic = 0;
    try std.testing.expectError(error.InvalidMagic, request.validate(8));

    var cancel = RequestHeader{ .flags = RequestFlags.cancel, .payload_len = 1 };
    try std.testing.expectError(error.InvalidCancel, cancel.validate(1));

    var reply = ReplyHeader{ .payload_len = 4 };
    try reply.validate(4);
    reply.codec = 99;
    try std.testing.expectError(error.InvalidCodec, reply.validate(4));
}
