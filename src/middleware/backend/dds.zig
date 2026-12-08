const ddsz = @import("ddsz");
const qos = @import("../qos.zig");
const std = @import("std");
const api = @import("../api.zig");
const Options = api.Options;
const TopicSpec = api.TopicSpec;
const RawTopic = api.RawTopic;
const Received = api.Received;

pub const Backend = struct {
    allocator: std.mem.Allocator,
    participant: *ddsz.Participant,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Backend {
        const participant = try allocator.create(ddsz.Participant);
        errdefer allocator.destroy(participant);
        participant.* = try ddsz.Participant.init(allocator, .{
            .domain_id = options.domain_id,
            .name = options.node_name,
            .interface_ip = options.interface_ip,
            .receive_buffer_bytes = options.receive_buffer_bytes,
            .app_thread_data_poll = true,
            .local_ipc = options.dds_local_ipc,
        });
        errdefer participant.deinit();
        try participant.start();
        return .{ .allocator = allocator, .participant = participant };
    }

    pub fn deinit(self: *Backend) void {
        self.participant.stop();
        self.participant.deinit();
        self.allocator.destroy(self.participant);
    }

    pub fn createRawTopic(self: *Backend, allocator: std.mem.Allocator, spec: TopicSpec) !RawTopic {
        const writer = try self.participant.createWriter(spec.name, spec.type_name, .{
            .qos = qos.writer(spec.qos),
        });
        errdefer self.participant.destroyWriter(writer);
        const reader = try self.participant.createReader(spec.name, spec.type_name, .{
            .qos = qos.reader(spec.qos),
        });
        errdefer self.participant.destroyReader(reader);

        const state = try allocator.create(RawState);
        errdefer allocator.destroy(state);
        state.* = .{
            .allocator = allocator,
            .participant = self.participant,
            .writer = writer,
            .reader = reader,
        };
        return .{ .ctx = state, .vtable = &vtable };
    }
};

pub const RawState = struct {
    allocator: std.mem.Allocator,
    participant: *ddsz.Participant,
    writer: *ddsz.dds.participant.LocalWriter,
    reader: *ddsz.dds.participant.LocalReader,

    fn publish(ctx: *anyopaque, payload: []const u8) anyerror!void {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        try self.writer.write(payload);
    }

    fn take(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?Received {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        const sample = self.reader.take(allocator) orelse return null;
        return .{
            .payload = sample.payload,
            .timestamp_ns = if (sample.timestamp.seconds != 0)
                @as(u64, @intCast(@max(sample.timestamp.seconds, 0))) * std.time.ns_per_s
            else
                null,
            .sequence_number = sample.sn.toI64(),
            .publisher_gid = sample.writer_guid.toBytes(),
        };
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        self.participant.destroyReader(self.reader);
        self.participant.destroyWriter(self.writer);
        self.allocator.destroy(self);
    }
};

pub const vtable = RawTopic.VTable{
    .publish = RawState.publish,
    .take = RawState.take,
    .deinit = RawState.deinit,
};
