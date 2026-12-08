//! Unit-test aggregation for the IPC package.
const std = @import("std");

test {
    _ = @import("abi.zig");
    _ = @import("platform.zig");
    _ = @import("core/qos.zig");
    _ = @import("core/types.zig");
    _ = @import("core/endpoint.zig");
    _ = @import("core/service.zig");
    _ = @import("shm/segment.zig");
    _ = @import("shm/allocator.zig");
    _ = @import("shm/ring.zig");
    _ = @import("shm/topic.zig");
    _ = @import("shm/topic_test.zig");
    _ = @import("shm/borrower_test.zig");
    _ = @import("shm/direct_test.zig");
    _ = @import("shm/generation_test.zig");
    _ = @import("ipc/control.zig");
    _ = @import("ipc/wakeup.zig");
    _ = @import("ipc/event.zig");
}
