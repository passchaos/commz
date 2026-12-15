const ipc = @import("ipc");
const Participant = @import("../../local/participant.zig").Participant;
const std = @import("std");
const api = @import("../api.zig");
const Options = api.Options;
const TopicSpec = api.TopicSpec;
const RawTopic = api.RawTopic;
const Received = api.Received;
const Loan = api.Loan;
const ReceivedView = api.ReceivedView;

const Topic = ipc.shm.topic.Topic;

const State = struct {
    const Entry = struct { topic: *Topic, references: usize = 1 };

    participant: Participant,
    topics: std.StringHashMapUnmanaged(Entry) = .empty,

    fn acquire(self: *State, config: ipc.shm.topic.CreateConfig) !*Topic {
        if (self.topics.getPtr(config.name)) |entry| {
            if (entry.topic.segment.mappedSize() > config.max_mapping_bytes) return error.SegmentTooLarge;
            entry.references += 1;
            return entry.topic;
        }
        try self.topics.ensureUnusedCapacity(self.participant.allocator, 1);
        const topic = try self.participant.createOrOpenTopic(config.name, config);
        self.topics.putAssumeCapacity(topic.name(), .{ .topic = topic });
        return topic;
    }

    fn release(self: *State, topic: *Topic) void {
        const entry = self.topics.getPtr(topic.name()).?;
        entry.references -= 1;
        if (entry.references == 0) {
            _ = self.topics.remove(topic.name());
            self.participant.destroyTopic(topic);
        }
    }
};

pub const Backend = struct {
    state: *State,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Backend {
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        state.* = .{ .participant = try Participant.init(allocator, .{
            .broker_path = options.broker_path,
            .registry_dir = options.registry_dir,
        }) };
        return .{ .state = state };
    }

    pub fn deinit(self: *Backend) void {
        const allocator = self.state.participant.allocator;
        self.state.topics.deinit(allocator);
        self.state.participant.deinit();
        allocator.destroy(self.state);
    }

    pub fn heartbeat(self: *Backend) void {
        self.state.participant.heartbeat();
    }

    pub fn createRawTopic(self: *Backend, allocator: std.mem.Allocator, spec: TopicSpec) !RawTopic {
        const topic = try self.state.acquire(.{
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

        errdefer self.state.release(topic);
        const state = try allocator.create(LocalRawState);
        errdefer allocator.destroy(state);
        state.* = .{
            .allocator = allocator,
            .backend = self.state,
            .topic = topic,
            .publisher = if (spec.role == .subscriber) null else topic.publisher(),
            .subscriber = if (spec.role == .publisher) null else try topic.subscribe(),
        };
        return .{ .ctx = state, .vtable = &local_vtable };
    }
};

const LocalRawState = struct {
    allocator: std.mem.Allocator,
    backend: *State,
    topic: *Topic,
    publisher: ?ipc.shm.topic.Publisher,
    subscriber: ?ipc.shm.topic.Subscriber,

    fn publish(ctx: *anyopaque, payload: []const u8) anyerror!void {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        switch (try (try self.sendEndpoint()).publishSlice(payload)) {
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
        const publisher = try self.sendEndpoint();
        const sample = publisher.loan() catch |err| {
            if (native_only and err == error.NoSpace) return null;
            return err;
        };
        return .{
            .owner = ctx,
            .payload = sample.payload,
            .native = .{ .local = .{ .publisher = publisher, .sample = sample } },
        };
    }

    fn publishBatch(ctx: *anyopaque, payloads: []const []const u8) anyerror!usize {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        const publisher = try self.sendEndpoint();
        const capacity = self.topic.arena.payloadCapacity();
        for (payloads) |payload| if (payload.len > capacity) return error.PayloadTooLarge;
        var count: usize = 0;
        while (count < payloads.len) {
            const remaining = payloads[count..];
            if (!self.topic.direct and self.topic.inline_max_bytes != 0 and
                remaining[0].len <= self.topic.inline_max_bytes)
            {
                const n = try publisher.publishSliceBatch(remaining);
                if (n == 0) break;
                count += n;
                continue;
            }
            var loans: [64]ipc.shm.topic.Loan = undefined;
            const n = publisher.loanBatch(loans[0..@min(loans.len, remaining.len)]);
            if (n == 0) break;
            // Every unpublished suffix, including a failed partial batch,
            // returns its loan; published loans are ignored by cancel.
            defer for (loans[0..n]) |*sample| publisher.cancel(sample);
            for (loans[0..n], remaining[0..n]) |*sample, payload| {
                @memcpy(sample.payload[0..payload.len], payload);
                try sample.setLength(payload.len);
            }
            const published = try publisher.publishBatch(loans[0..n]);
            count += published;
            if (published != n) break;
        }
        return count;
    }

    fn takeView(ctx: *anyopaque) anyerror!?ReceivedView {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        const sample = (try (try self.receiveEndpoint()).take()) orelse return null;
        return ReceivedView.fromLocal(sample);
    }

    fn takeBatch(ctx: *anyopaque, out: []ReceivedView) anyerror!usize {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        const subscriber = try self.receiveEndpoint();
        var count: usize = 0;
        errdefer for (out[0..count]) |*view| view.release();
        while (count < out.len) {
            var samples: [64]ipc.shm.topic.Received = undefined;
            const n = try subscriber.takeBatch(samples[0..@min(samples.len, out.len - count)]);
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

    fn sendEndpoint(self: *LocalRawState) !*ipc.shm.topic.Publisher {
        return if (self.publisher) |*publisher| publisher else error.UnsupportedOperation;
    }

    fn receiveEndpoint(self: *LocalRawState) !*ipc.shm.topic.Subscriber {
        return if (self.subscriber) |*subscriber| subscriber else error.UnsupportedOperation;
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *LocalRawState = @ptrCast(@alignCast(ctx));
        if (self.subscriber) |*subscriber| subscriber.deinit();
        self.backend.release(self.topic);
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
