//! ROS2 compatibility scaffolding. The default module has no bridge; an
//! optional `r2z` ByteMultiArray bridge lives in `bridge.zig` and is built only
//! with `-Dros=true`.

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
