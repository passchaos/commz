//! Zenoh adapter scaffolding. A protocol subset/bridge is not implemented.

const std = @import("std");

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

test "zenoh: scaffold is unavailable" {
    try std.testing.expect(!available());
}
