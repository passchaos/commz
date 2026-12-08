const ipc = @import("ipc");
const discovery = @import("discovery");
const std = @import("std");
const api = @import("../api.zig");
const Options = api.Options;
const TopicSpec = api.TopicSpec;
const RawTopic = api.RawTopic;
const Received = api.Received;

pub const Backend = struct {
    pub fn createRawTopic(
        self: *Backend,
        allocator: std.mem.Allocator,
        options: Options,
        spec: TopicSpec,
    ) !RawTopic {
        _ = self;
        const topic = if (options.registry_dir) |dir| blk: {
            const registry = discovery.fs_registry.Registry.init(allocator, dir);
            const opened = try registry.createOrOpen(spec.name, .{
                .name = spec.name,
                .block_size = spec.block_size,
                .block_count = spec.block_count,
                .ring_capacity = spec.ring_capacity,
                .qos = spec.qos,
                .max_subscribers = spec.max_subscribers,
            });
            break :blk opened.topic;
        } else try ipc.shm.topic.Topic.create(allocator, .{
            .name = spec.name,
            .block_size = spec.block_size,
            .block_count = spec.block_count,
            .ring_capacity = spec.ring_capacity,
            .qos = spec.qos,
            .max_subscribers = spec.max_subscribers,
        });

        errdefer topic.deinit();
        const state = try allocator.create(LocalRawState);
        errdefer allocator.destroy(state);
        state.* = .{
            .allocator = allocator,
            .topic = topic,
            .publisher = topic.publisher(),
            .subscriber = try topic.subscribe(),
        };
        return .{ .ctx = state, .vtable = &local_vtable };
    }
};

const LocalRawState = struct {
    allocator: std.mem.Allocator,
    topic: *ipc.shm.topic.Topic,
    publisher: ipc.shm.topic.Publisher,
    subscriber: ipc.shm.topic.Subscriber,

    fn publish(ctx: *anyopaque, payload: []const u8) anyerror!void {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        _ = try self.publisher.publishSlice(payload);
    }

    fn take(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?Received {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        var sample = (try self.subscriber.take()) orelse return null;
        defer sample.release();
        const copy = try allocator.dupe(u8, sample.payload);
        return .{
            .payload = copy,
            .timestamp_ns = if (sample.timestamp_ns != 0) sample.timestamp_ns else null,
        };
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        self.subscriber.deinit();
        self.topic.deinit();
        self.allocator.destroy(self);
    }
};

const local_vtable = RawTopic.VTable{
    .publish = LocalRawState.publish,
    .take = LocalRawState.take,
    .deinit = LocalRawState.deinit,
};
