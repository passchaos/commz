//! Unit-test root. Importing the source files directly (rather than through the
//! `commz` package module) makes Zig collect every module-level `test` block.
//!
//! Only mainline modules are listed here. Deferred modules (transport, ros,
//! zenoh, record, network discovery, multi-node device adapters) are excluded
//! from the default test graph.

const std = @import("std");

test {
    _ = @import("abi.zig");
    _ = @import("platform.zig");
    _ = @import("status.zig");
    _ = @import("core/qos.zig");
    _ = @import("core/types.zig");
    _ = @import("core/endpoint.zig");
    _ = @import("core/participant.zig");
    _ = @import("core/service.zig");
    _ = @import("shm/segment.zig");
    _ = @import("shm/allocator.zig");
    _ = @import("shm/ring.zig");
    _ = @import("shm/topic.zig");
    _ = @import("shm/topic_test.zig");
    _ = @import("ipc/control.zig");
    _ = @import("ipc/wakeup.zig");
    _ = @import("ipc/event.zig");
    _ = @import("discovery/registry.zig");
    _ = @import("discovery/broker.zig");
    _ = @import("discovery/persist.zig");
    _ = @import("discovery/fs_registry.zig");
    _ = @import("rpc/root.zig");
    _ = @import("rpc/wire.zig");
    _ = @import("rpc/codec.zig");
    _ = @import("rpc/service.zig");
    _ = @import("rpc/local.zig");
    _ = @import("rpc/local_test.zig");
    _ = @import("device/root.zig");
    _ = @import("device/types.zig");
    _ = @import("device/dmabuf.zig");
    _ = @import("device/cuda_ipc.zig");
    _ = @import("device/topology.zig");
    _ = @import("device/nvml.zig");
}

test "unit root: implementation status is explicit" {
    const status = @import("status.zig");
    try std.testing.expectEqual(status.Status.implemented, status.find("shm/abi").?.status);
    try std.testing.expectEqual(status.Status.partial, status.find("rpc").?.status);
    try std.testing.expectEqual(status.Status.partial, status.find("device").?.status);
    try std.testing.expectEqual(status.Status.deferred, status.find("transport").?.status);
}

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    allocations: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocations += 1;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "unit: IPC publish/take/release do not allocate" {
    const topic_mod = @import("shm/topic.zig");
    var counting = CountingAllocator{ .backing = std.testing.allocator };
    const allocator = counting.allocator();

    var topic = try topic_mod.Topic.create(allocator, .{
        .name = "no-alloc",
        .block_size = 256,
        .block_count = 2,
        .ring_capacity = 4,
        .inline_max_bytes = 32,
    });
    defer topic.deinit();

    const baseline = counting.allocations;
    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loan = try publisher.loan();
    @memcpy(loan.payload[0..4], "ping");
    try loan.setLength(4);
    try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publish(&loan));

    var received = (try subscriber.take()).?;
    received.release();

    try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publishSlice("inline"));
    var inline_received = (try subscriber.take()).?;
    inline_received.release();

    try std.testing.expectEqual(baseline, counting.allocations);
}
