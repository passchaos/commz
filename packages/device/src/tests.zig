//! Unit-test aggregation for the device package.
const std = @import("std");

test {
    _ = @import("root.zig");
    _ = @import("types.zig");
    _ = @import("dmabuf.zig");
    _ = @import("cuda_ipc.zig");
    _ = @import("topology.zig");
    _ = @import("nvml.zig");
    _ = @import("nvml_test.zig");
}
