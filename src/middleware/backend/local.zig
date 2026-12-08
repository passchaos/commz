const ipc = @import("ipc");
const discovery = @import("discovery");
const std = @import("std");
const api = @import("../api.zig");
const Options = api.Options;
const TopicSpec = api.TopicSpec;
const RawTopic = api.RawTopic;
const Received = api.Received;
const Loan = api.Loan;
const ReceivedView = api.ReceivedView;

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
                .max_mapping_bytes = spec.max_mapping_bytes,
                .spsc = spec.spsc,
                .track_stats = spec.track_stats,
                .block_size = spec.block_size,
                .block_count = spec.block_count,
                .ring_capacity = spec.ring_capacity,
                .qos = spec.qos,
                .max_subscribers = spec.max_subscribers,
                .inline_max_bytes = spec.inline_max_bytes,
            });
            break :blk opened.topic;
        } else try ipc.shm.topic.Topic.create(allocator, .{
            .name = spec.name,
            .max_mapping_bytes = spec.max_mapping_bytes,
            .spsc = spec.spsc,
            .track_stats = spec.track_stats,
            .block_size = spec.block_size,
            .block_count = spec.block_count,
            .ring_capacity = spec.ring_capacity,
            .qos = spec.qos,
            .max_subscribers = spec.max_subscribers,
            .inline_max_bytes = spec.inline_max_bytes,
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
        switch (try self.publisher.publishSlice(payload)) {
            .published, .dropped_oldest => {},
            .would_block => return error.WouldBlock,
            .dropped_newest => return error.Dropped,
        }
    }

    fn loan(ctx: *anyopaque, max_payload: usize, native_only: bool) anyerror!?Loan {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        if (max_payload > self.topic.arena.payloadCapacity()) {
            if (native_only) return null;
            return error.PayloadTooLarge;
        }
        const sample = self.publisher.loan() catch |err| {
            if (native_only and err == error.NoSpace) return null;
            return err;
        };
        return .{
            .owner = ctx,
            .payload = sample.payload,
            .native = .{ .local = .{ .publisher = &self.publisher, .sample = sample } },
        };
    }

    fn publishBatch(ctx: *anyopaque, payloads: []const []const u8) anyerror!usize {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        const capacity = self.topic.arena.payloadCapacity();
        for (payloads) |payload| if (payload.len > capacity) return error.PayloadTooLarge;
        var count: usize = 0;
        while (count < payloads.len) {
            const remaining = payloads[count..];
            if (!self.topic.direct and self.topic.inline_max_bytes != 0 and
                remaining[0].len <= self.topic.inline_max_bytes)
            {
                const n = try self.publisher.publishSliceBatch(remaining);
                if (n == 0) break;
                count += n;
                continue;
            }
            var loans: [64]ipc.shm.topic.Loan = undefined;
            const n = self.publisher.loanBatch(loans[0..@min(loans.len, remaining.len)]);
            if (n == 0) break;
            // Every unpublished suffix, including a failed partial batch,
            // returns its loan; published loans are ignored by cancel.
            defer for (loans[0..n]) |*sample| self.publisher.cancel(sample);
            for (loans[0..n], remaining[0..n]) |*sample, payload| {
                @memcpy(sample.payload[0..payload.len], payload);
                try sample.setLength(payload.len);
            }
            const published = try self.publisher.publishBatch(loans[0..n]);
            count += published;
            if (published != n) break;
        }
        return count;
    }

    fn takeView(ctx: *anyopaque) anyerror!?ReceivedView {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        const sample = (try self.subscriber.take()) orelse return null;
        return ReceivedView.fromLocal(sample);
    }

    fn takeBatch(ctx: *anyopaque, out: []ReceivedView) anyerror!usize {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        var count: usize = 0;
        errdefer for (out[0..count]) |*view| view.release();
        while (count < out.len) {
            var samples: [64]ipc.shm.topic.Received = undefined;
            const n = try self.subscriber.takeBatch(samples[0..@min(samples.len, out.len - count)]);
            for (samples[0..n], out[count..][0..n]) |sample, *view| view.* = ReceivedView.fromLocal(sample);
            count += n;
            if (n == 0) break;
        }
        return count;
    }

    fn take(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?Received {
        var sample = (try takeView(ctx)) orelse return null;
        defer sample.release();
        const copy = try allocator.dupe(u8, sample.payload());
        return .{
            .payload = copy,
            .timestamp_ns = sample.info.timestamp_ns,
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
    .loan = LocalRawState.loan,
    .publish_batch = LocalRawState.publishBatch,
    .take_view = LocalRawState.takeView,
    .take_batch = LocalRawState.takeBatch,
};
