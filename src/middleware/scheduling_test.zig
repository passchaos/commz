const std = @import("std");
const ipc = @import("ipc");
const discovery = @import("discovery");
const ddsz = @import("ddsz");
const middleware = @import("../middleware.zig");

test "middleware: reactor ownership keeps application steps out of the control loop" {
    var mw = try middleware.Middleware.init(std.testing.allocator, .{
        .backend = .dds,
        .domain_id = 189,
        .start_reactor = false,
        .dds_local_ipc = false,
    });
    defer mw.deinit();
    const participant = mw.backend.dds.participant;
    // Simulate a reactor that owns the control loop without a concurrent
    // thread changing its counters during this deterministic regression.
    participant.running.store(true, .release);
    defer participant.running.store(false, .release);
    participant.fast_steps = 7;
    try mw.step(0);
    try std.testing.expectEqual(@as(u32, 7), participant.fast_steps);
    participant.running.store(false, .release);
    try mw.step(0);
    try std.testing.expect(participant.fast_steps != 7);
}

test "middleware: foreground scheduling and native budgets reach DDS and ROS 2" {
    inline for (.{ middleware.BackendKind.dds, middleware.BackendKind.ros2 }) |backend| {
        const dir = try std.fmt.allocPrint(std.testing.allocator, "/tmp/commz-mw-config-{d}-{s}", .{ std.os.linux.getpid(), @tagName(backend) });
        defer std.testing.allocator.free(dir);
        defer {
            const registry = discovery.fs_registry.Registry.init(std.testing.allocator, dir);
            const entries = registry.list(std.testing.allocator) catch &.{};
            defer std.testing.allocator.free(entries);
            for (entries) |entry| _ = registry.remove(entry.nameSlice());
            std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
        }
        var mw = try middleware.Middleware.init(std.testing.allocator, .{
            .backend = backend,
            .domain_id = if (backend == .dds) 190 else 191,
            .node_name = "mw_native_config",
            .start_reactor = false,
            .app_thread_data_poll = false,
            .ros2_local_ipc = true,
            .local_ipc_options = .{
                .registry_dir = dir,
                .max_payload = 128,
                .block_budget = 16 * 1024,
                .total_budget = 64 * 1024,
                .zero_copy_threshold = 0,
                .lean = true,
                .grow = true,
            },
        });
        defer mw.deinit();
        const participant: *ddsz.Participant = switch (mw.backend) {
            .dds => |value| value.participant,
            .ros2 => |value| value.context.participant,
            .local => unreachable,
        };
        try std.testing.expect(!participant.reactorRunning());
        try std.testing.expect(!participant.application_poll.enabled());
        try std.testing.expectEqualStrings(dir, participant.config.local_ipc_registry_dir.?);
        try std.testing.expectEqual(@as(u32, 128), participant.config.local_ipc_max_payload);
        try std.testing.expectEqual(@as(u64, 16 * 1024), participant.config.local_ipc_block_budget);
        try std.testing.expectEqual(@as(u64, 64 * 1024), participant.config.local_ipc_total_budget);
        try std.testing.expectEqual(@as(u32, 0), participant.config.local_ipc_zero_copy_threshold);
        try std.testing.expect(participant.config.local_ipc_lean and participant.config.local_ipc_grow);
        const bus = participant.local_bus orelse return error.MissingBus;
        try mw.step(0);
        const stats = bus.memoryStats();
        try std.testing.expectEqual(@as(u64, 64 * 1024), stats.limit);
        try std.testing.expect(stats.mapped_bytes <= stats.limit);
    }
}

test "middleware: local mapping admission and direct SPSC configuration" {
    var mw = try middleware.Middleware.init(std.testing.allocator, .{});
    defer mw.deinit();
    try std.testing.expectError(error.SegmentTooLarge, mw.createRawTopic(.{ .name = "mw-too-large", .max_mapping_bytes = 1 }));
    var topic = try mw.createRawTopic(.{
        .name = "mw-direct-config",
        .spsc = true,
        .track_stats = false,
        .max_subscribers = 1,
        .block_count = 1,
        .ring_capacity = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    var loan = try topic.loan(4);
    defer loan.discard();
    const native_topic = loan.native.local.sample.topic;
    try std.testing.expect(native_topic.direct);
    try std.testing.expect(native_topic.header.flags & ipc.abi.Flags.no_stats != 0);
    @memcpy(loan.payload[0..4], "ping");
    try topic.publishLoan(&loan, 4);
    var view = (try topic.takeView()).?;
    defer view.release();
    try std.testing.expectEqualStrings("ping", view.payload());
}

test "middleware: foreground DDS and ROS 2 native typed delivery reuses storage" {
    const Message = struct { id: u32, value: u64 };
    inline for (.{ middleware.BackendKind.dds, middleware.BackendKind.ros2 }) |backend| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var mw = try middleware.Middleware.init(failing.allocator(), .{
            .backend = backend,
            .domain_id = if (backend == .dds) 187 else 188,
            .node_name = "mw_native_typed",
            .start_reactor = false,
            .ros2_local_ipc = true,
            .local_ipc_options = .{ .lean = true, .zero_copy_threshold = 0 },
        });
        defer mw.deinit();
        var topic = try mw.createTypedTopic(Message, .{
            .name = "/mw/native/typed",
            .qos = .{ .reliability = .best_effort, .history = .keep_all },
        });
        defer topic.deinit();
        // Establish native routing and the receiver's target cache before
        // forbidding backing allocator operations.
        var probe = (try topic.raw.tryLoan(20)) orelse return error.MissingNativeLoan;
        try std.testing.expect(probe.native.dds.bus != null);
        probe.discard();
        try topic.publish(.{ .id = 1, .value = 2 });
        const warm = (try topic.take()) orelse return error.NoSample;
        try std.testing.expectEqual(@as(u64, 2), warm.value);
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        for (0..32) |index| {
            try topic.publish(.{ .id = @intCast(index), .value = index * 7 });
            const value = (try topic.take()) orelse return error.NoSample;
            try std.testing.expectEqual(@as(u32, @intCast(index)), value.id);
            try std.testing.expectEqual(@as(u64, index * 7), value.value);
        }
        try std.testing.expectEqual(@as(usize, 0), topic.encoding_buffer.capacity);
        try std.testing.expect(!failing.has_induced_failure);
    }
}
