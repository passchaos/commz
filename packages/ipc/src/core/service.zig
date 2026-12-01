//! Canonical service/method descriptors and RPC topic configuration.
//!
//! This is the single service model used by `commz.rpc`; `rpc/service.zig`
//! re-exports these types so existing imports keep working. Handler function
//! pointers live in `rpc/local.zig` because they reference the call context and
//! reply sink.

const std = @import("std");
const qos_mod = @import("qos.zig");

pub const CallId = u64;

pub const Method = struct {
    id: u32,
    name: []const u8,
};

pub const Service = struct {
    name: []const u8,
    interface_id: u64,
    methods: []const Method,

    pub fn findMethod(self: Service, id: u32) ?Method {
        for (self.methods) |method| {
            if (method.id == id) return method;
        }
        return null;
    }

    pub fn validate(self: Service) !void {
        if (self.name.len == 0 or self.name.len > 64) return error.InvalidName;
        if (self.methods.len == 0) return error.EmptyService;
        for (self.methods, 0..) |method, index| {
            if (method.id == 0) return error.InvalidMethodId;
            if (method.name.len == 0 or method.name.len > 64) return error.InvalidMethodName;
            for (self.methods[index + 1 ..]) |other| {
                if (other.id == method.id) return error.DuplicateMethodId;
            }
        }
    }
};

pub const Config = struct {
    block_size: u64 = 4096,
    block_count: u64 = 64,
    ring_capacity: u64 = 32,
    qos: qos_mod.Qos = .{ .overflow = .block, .history = .keep_all },
    /// Single-producer/single-consumer topic fast path. Only enable when the
    /// service has one client.
    spsc: bool = false,
    /// Number of clients that can share the reply topic. One keeps the
    /// single-subscriber fast path; values above one create a fan-out reply
    /// topic so every client receives every reply and filters by request id
    /// instead of stealing another client's reply.
    max_clients: u32 = 1,
    /// Skip statistics counters on the RPC topics.
    track_stats: bool = true,
    /// Spin duration before falling back to a blocking wait.
    spin_ns: u64 = 50_000,
};

pub const ServiceStatus = enum {
    /// Descriptor/config types are defined here; the working local
    /// request/reply transport lives in `commz.rpc` (`rpc/local.zig`).
    partial,
};

pub fn status() ServiceStatus {
    return .partial;
}

test "service: duplicate and invalid methods are rejected" {
    const methods = [_]Method{
        .{ .id = 1, .name = "echo" },
        .{ .id = 2, .name = "sum" },
    };
    const good = Service{ .name = "calc", .interface_id = 7, .methods = &methods };
    try good.validate();
    try std.testing.expect(good.findMethod(2) != null);
    try std.testing.expect(good.findMethod(9) == null);

    const duplicates = [_]Method{
        .{ .id = 1, .name = "a" },
        .{ .id = 1, .name = "b" },
    };
    try std.testing.expectError(error.DuplicateMethodId, (Service{ .name = "calc", .interface_id = 7, .methods = &duplicates }).validate());
    try std.testing.expectError(error.EmptyService, (Service{ .name = "calc", .interface_id = 7, .methods = &.{} }).validate());
}
