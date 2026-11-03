//! RPC surface scaffolding. No request/reply transport is implemented in the
//! IPC milestone; the wire/schema work belongs to the later `commz.rpc` step.

const std = @import("std");
const qos_mod = @import("../core/qos.zig");

pub const RequestId = u64;

pub const StreamMode = enum(u8) {
    unary,
    server_streaming,
    client_streaming,
    bidirectional,
};

pub const CallOptions = struct {
    deadline_ns: ?u64 = null,
    stream: StreamMode = .unary,
    cancel_on_drop: bool = true,
    qos: qos_mod.Qos = .{},
};

pub const Capability = struct {
    name: []const u8,
    read: bool = false,
    write: bool = false,
    call: bool = false,
};

pub const Status = enum {
    scaffolded,
    implemented,
};

pub fn status() Status {
    return .scaffolded;
}

pub fn available() bool {
    return false;
}

test "rpc: scaffold reports itself unavailable" {
    try std.testing.expect(!available());
    try std.testing.expectEqual(Status.scaffolded, status());
}
