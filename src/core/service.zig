//! Service/action descriptors. The local IPC milestone does not implement
//! request/reply yet; these types define the stable surface that the RPC
//! milestone will fill in.

const std = @import("std");
const qos_mod = @import("qos.zig");

pub const CallId = u64;

pub const ServiceConfig = struct {
    name: []const u8,
    qos: qos_mod.Qos = .{},
    max_in_flight: u32 = 64,
    max_request_bytes: u64 = 1 << 20,
    max_reply_bytes: u64 = 1 << 20,
};

pub const CallState = enum(u8) {
    created,
    sent,
    streaming,
    cancelled,
    deadline_exceeded,
    completed,
    failed,
};

pub const ServiceStatus = enum {
    /// Types exist, but no local request/reply transport is wired yet.
    not_implemented,
};

pub fn status() ServiceStatus {
    return .not_implemented;
}

pub fn validateConfig(config: ServiceConfig) !void {
    if (config.name.len == 0 or config.name.len > 64) return error.InvalidName;
    if (config.max_in_flight == 0) return error.InvalidInFlight;
    if (config.max_request_bytes == 0 or config.max_reply_bytes == 0) return error.InvalidSize;
    try config.qos.validate();
}

test "service: config validation is bounded" {
    const good = ServiceConfig{ .name = "control" };
    try validateConfig(good);
    try std.testing.expectError(error.InvalidName, validateConfig(.{ .name = "" }));
    try std.testing.expectError(error.InvalidInFlight, validateConfig(.{ .name = "x", .max_in_flight = 0 }));
}
