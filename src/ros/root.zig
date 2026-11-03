//! ROS2 compatibility scaffolding. `r2z` will own RMW bridge semantics; no
//! bridge exists in the IPC milestone.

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

test "ros: scaffold is unavailable" {
    try std.testing.expect(!available());
}
