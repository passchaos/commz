//! Local RPC: request/reply, server streaming, cancel, deadline, capability,
//! and raw/Cap'n Proto/FlatBuffers payload validation.

const std = @import("std");

pub const wire = @import("wire.zig");
pub const codec = @import("codec.zig");
pub const service = @import("service.zig");
pub const local = @import("local.zig");
pub const grpc = @import("grpc.zig");

pub const Server = local.Server;
pub const Client = local.Client;
pub const CallContext = local.CallContext;
pub const ReplySink = local.ReplySink;
pub const CallOptions = local.CallOptions;
pub const CallResult = local.CallResult;
pub const Handler = local.Handler;
pub const HandlerEntry = local.HandlerEntry;

pub const Status = enum {
    partial,
};

pub fn status() Status {
    return .partial;
}

pub fn available() bool {
    return true;
}

comptime {
    _ = wire;
    _ = codec;
    _ = service;
    _ = local;
    _ = grpc;
}

test {
    std.testing.refAllDecls(@This());
}
