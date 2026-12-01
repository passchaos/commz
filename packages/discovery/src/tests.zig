//! Unit-test aggregation for the local discovery package.
const std = @import("std");

test {
    _ = @import("registry.zig");
    _ = @import("broker.zig");
    _ = @import("persist.zig");
    _ = @import("fs_registry.zig");
}
