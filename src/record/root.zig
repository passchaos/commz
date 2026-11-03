//! MCAP recording scaffolding. `mcap` will own the wire format; recording and
//! replay are not implemented.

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

test "record: scaffold is unavailable" {
    try std.testing.expect(!available());
}
