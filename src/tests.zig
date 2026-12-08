//! Unit-test root for the unified middleware. Package-local tests live in
//! `packages/ipc`, `packages/discovery`, `packages/device`, `packages/ddsz`
//! and `packages/ros2-client`; this root covers `src/local`, `src/rpc`, the
//! middleware facade and the status table.
const std = @import("std");
const ipc = @import("ipc");

test {
    _ = @import("local/participant.zig");
    _ = @import("rpc/root.zig");
    _ = @import("rpc/wire.zig");
    _ = @import("rpc/codec.zig");
    _ = @import("rpc/service.zig");
    _ = @import("rpc/local.zig");
    _ = @import("rpc/local_test.zig");
    _ = @import("middleware.zig");
    _ = @import("middleware/typed_test.zig");
    _ = @import("middleware/topic_test.zig");
    _ = @import("middleware/scheduling_test.zig");
    _ = @import("middleware/qos_test.zig");
    _ = @import("status.zig");
}

test "unit root: implementation status is explicit" {
    const status = @import("status.zig");
    try std.testing.expectEqual(status.Status.implemented, status.find("ipc/shm/abi").?.status);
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
    const topic_mod = ipc.shm.topic;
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

const middleware = @import("middleware.zig");

const MiddlewarePose = struct {
    x: f64 = 0,
    y: f64 = 0,
};

test "middleware local typed topic round trip" {
    var mw = try middleware.Middleware.init(std.testing.allocator, .{ .backend = .local });
    defer mw.deinit();
    var topic = try mw.createTypedTopic(MiddlewarePose, .{
        .name = "mw_local_pose",
        .max_subscribers = 2,
    });
    defer topic.deinit();

    try topic.publish(.{ .x = 1.5, .y = -2.5 });
    const value = (try topic.take()) orelse return error.NoSample;
    try std.testing.expectEqual(@as(f64, 1.5), value.x);
    try std.testing.expectEqual(@as(f64, -2.5), value.y);
}

test "middleware local filesystem registry shares a topic" {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/commz-mw-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    std.Io.Dir.cwd().createDirPath(std.testing.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};

    var a = try middleware.Middleware.init(allocator, .{
        .backend = .local,
        .registry_dir = dir,
    });
    defer a.deinit();
    var b = try middleware.Middleware.init(allocator, .{
        .backend = .local,
        .registry_dir = dir,
    });
    defer b.deinit();

    var topic_a = try a.createRawTopic(.{
        .name = "mw_registry_topic",
        .max_subscribers = 4,
    });
    defer topic_a.deinit();
    var topic_b = try b.createRawTopic(.{
        .name = "mw_registry_topic",
        .max_subscribers = 4,
    });
    defer topic_b.deinit();

    try topic_a.publish("shared");
    const received = (try topic_b.take(allocator)) orelse return error.NoSample;
    defer allocator.free(received.payload);
    try std.testing.expectEqualStrings("shared", received.payload);
}

test "middleware dds backend creates a raw topic" {
    var mw = try middleware.Middleware.init(std.testing.allocator, .{
        .backend = .dds,
        .domain_id = 198,
        .node_name = "mw_dds",
    });
    defer mw.deinit();
    var topic = try mw.createRawTopic(.{
        .name = "mw/dds/raw",
        .type_name = "commz::msg::dds_::Raw_",
    });
    defer topic.deinit();
    try mw.step(1);
}

test "middleware ros2 backend creates a raw topic" {
    var mw = try middleware.Middleware.init(std.testing.allocator, .{
        .backend = .ros2,
        .domain_id = 197,
        .node_name = "mw_ros2",
    });
    defer mw.deinit();
    var topic = try mw.createRawTopic(.{
        .name = "/mw/ros2/raw",
        .type_name = "commz::msg::dds_::Raw_",
    });
    defer topic.deinit();
    try mw.step(1);
}
