//! QoS policy values shared by IPC, RPC and transport endpoints.
//!
//! The first IPC milestone implements queue overflow behavior and deadline
//! validation. Durability/liveliness are represented explicitly so that later
//! discovery and transport layers can consume the same descriptors instead of
//! inventing incompatible policy structs.

const std = @import("std");

pub const Reliability = enum(u8) {
    best_effort,
    reliable,
};

pub const History = enum(u8) {
    keep_last,
    keep_all,
};

pub const Durability = enum(u8) {
    @"volatile",
    transient_local,
};

pub const Liveliness = enum(u8) {
    automatic,
    manual_by_topic,
    manual_by_node,
};

pub const OverflowPolicy = enum(u8) {
    /// Reject the new loan when the queue is full.
    drop_newest,
    /// Evict the oldest queued sample to make room.
    drop_oldest,
    /// Leave the loan outstanding; the caller may retry or cancel.
    block,
};

pub const max_depth: u32 = 1 << 20;

pub const Qos = struct {
    reliability: Reliability = .reliable,
    history: History = .keep_last,
    durability: Durability = .@"volatile",
    liveliness: Liveliness = .automatic,
    overflow: OverflowPolicy = .drop_oldest,
    depth: u32 = 16,
    deadline_ns: ?u64 = null,
    lifespan_ns: ?u64 = null,
    liveliness_lease_ns: ?u64 = null,

    pub fn validate(self: Qos) !void {
        if (self.depth == 0 or self.depth > max_depth) return error.InvalidDepth;
        if (self.deadline_ns) |v| if (v == 0) return error.InvalidDeadline;
        if (self.lifespan_ns) |v| if (v == 0) return error.InvalidLifespan;
        if (self.liveliness_lease_ns) |v| if (v == 0) return error.InvalidLivelinessLease;
    }

    pub fn isReliable(self: Qos) bool {
        return self.reliability == .reliable;
    }
};

pub const default = Qos{};

test "qos: defaults are valid" {
    try default.validate();
    try std.testing.expect(default.isReliable());
}

test "qos: hostile depth and zero durations are rejected" {
    try std.testing.expectError(error.InvalidDepth, (Qos{ .depth = 0 }).validate());
    try std.testing.expectError(error.InvalidDepth, (Qos{ .depth = max_depth + 1 }).validate());
    try std.testing.expectError(error.InvalidDeadline, (Qos{ .deadline_ns = 0 }).validate());
    try std.testing.expectError(error.InvalidLifespan, (Qos{ .lifespan_ns = 0 }).validate());
    try std.testing.expectError(error.InvalidLivelinessLease, (Qos{ .liveliness_lease_ns = 0 }).validate());
}
