const ddsz = @import("ddsz");
const qos = @import("../qos.zig");
const std = @import("std");
const api = @import("../api.zig");
const Options = api.Options;
const TopicSpec = api.TopicSpec;
const RawTopic = api.RawTopic;
const Received = api.Received;
const Loan = api.Loan;
const ReceivedView = api.ReceivedView;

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
            .bind_ipv4_interface = true,
            .receive_buffer_bytes = options.receive_buffer_bytes,
            .app_thread_data_poll = options.app_thread_data_poll,
            .local_ipc = options.dds_local_ipc,
            .local_ipc_registry_dir = options.local_ipc_options.registry_dir,
            .local_ipc_max_payload = options.local_ipc_options.max_payload,
            .local_ipc_block_budget = options.local_ipc_options.block_budget,
            .local_ipc_total_budget = options.local_ipc_options.total_budget,
            .local_ipc_zero_copy_threshold = options.local_ipc_options.zero_copy_threshold,
            .local_ipc_lean = options.local_ipc_options.lean,
            .local_ipc_grow = options.local_ipc_options.grow,
        });
        errdefer participant.deinit();
        if (options.start_reactor) try participant.start();
        return .{ .allocator = allocator, .participant = participant };
    }

    pub fn step(self: *Backend, timeout_ms: i32) !void {
        if (!self.participant.reactorRunning()) return self.participant.step(timeout_ms);
        _ = self.participant.pollUserData();
        const sleep_ms: u64 = if (timeout_ms < 0) 1 else @intCast(@min(timeout_ms, 5));
        if (sleep_ms != 0) ddsz.transport.sleepMs(sleep_ms);
    }

    pub fn deinit(self: *Backend) void {
        self.participant.stop();
        self.participant.deinit();
        self.allocator.destroy(self.participant);
    }

    pub fn createRawTopic(self: *Backend, allocator: std.mem.Allocator, spec: TopicSpec) !RawTopic {
        return createRawEndpoint(self.participant, allocator, spec);
    }
};

pub fn createRawEndpoint(participant: *ddsz.Participant, allocator: std.mem.Allocator, spec: TopicSpec) !RawTopic {
    const writer = if (spec.role == .subscriber) null else try participant.createWriter(spec.name, spec.type_name, .{
        .qos = qos.writer(spec.qos),
    });
    errdefer if (writer) |w| participant.destroyWriter(w);
    const reader = if (spec.role == .publisher) null else try participant.createReader(spec.name, spec.type_name, .{
        .qos = qos.reader(spec.qos),
    });
    errdefer if (reader) |r| participant.destroyReader(r);
    const state = try allocator.create(RawState);
    state.* = .{ .allocator = allocator, .participant = participant, .writer = writer, .reader = reader };
    return .{ .ctx = state, .vtable = &vtable };
}

const RawState = struct {
    allocator: std.mem.Allocator,
    participant: *ddsz.Participant,
    writer: ?*ddsz.dds.participant.LocalWriter,
    reader: ?*ddsz.dds.participant.LocalReader,

    fn publish(ctx: *anyopaque, payload: []const u8) anyerror!void {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        try (self.writer orelse return error.UnsupportedOperation).write(payload);
    }

    fn loan(ctx: *anyopaque, max_payload: usize, native_only: bool) anyerror!?Loan {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        const writer = self.writer orelse return error.UnsupportedOperation;
        const native = if (native_only)
            self.participant.tryLoan(writer, &.{}, max_payload) orelse return null
        else
            try writer.loan(&.{}, max_payload);
        return .{ .owner = ctx, .payload = native.payload, .native = .{ .dds = native } };
    }

    fn publishBatch(ctx: *anyopaque, payloads: []const []const u8) anyerror!usize {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        try (self.writer orelse return error.UnsupportedOperation).writeBatch(payloads);
        return payloads.len;
    }

    fn publishBatchProgress(ctx: *anyopaque, payloads: []const []const u8, accepted: *usize) anyerror!void {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        return (self.writer orelse return error.UnsupportedOperation).writeBatchProgress(payloads, accepted);
    }

    fn takeView(ctx: *anyopaque) anyerror!?ReceivedView {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        const reader = self.reader orelse return error.UnsupportedOperation;
        if (reader.takeBorrowed()) |sample| {
            return .{
                .native = .{ .borrowed = sample },
                .info = .{
                    .timestamp_ns = timestampNs(sample.timestamp),
                    .sequence_number = sample.sn.toI64(),
                    .publisher_gid = sample.writer_guid.toBytes(),
                },
            };
        }
        var native = try reader.takeLoan(self.allocator, 1);
        if (native.samples.len == 0) {
            native.deinit(self.allocator);
            return null;
        }
        const sample = native.samples[0];
        return .{
            .native = .{ .dds = .{ .loan = native, .allocator = self.allocator } },
            .info = .{
                .timestamp_ns = timestampNs(sample.timestamp),
                .sequence_number = sample.sn.toI64(),
                .publisher_gid = sample.writer_guid.toBytes(),
                .valid = sample.valid,
            },
        };
    }

    fn takeBatch(ctx: *anyopaque, out: []ReceivedView) anyerror!usize {
        var count: usize = 0;
        errdefer for (out[0..count]) |*view| view.release();
        while (count < out.len) {
            out[count] = (try takeView(ctx)) orelse break;
            count += 1;
        }
        return count;
    }

    fn take(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?Received {
        var sample = (try takeView(ctx)) orelse return null;
        defer sample.release();
        return .{
            .payload = try allocator.dupe(u8, sample.payload()),
            .timestamp_ns = sample.info.timestamp_ns,
            .sequence_number = sample.info.sequence_number,
            .publisher_gid = sample.info.publisher_gid,
        };
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *RawState = @ptrCast(@alignCast(ctx));
        if (self.reader) |reader| self.participant.destroyReader(reader);
        if (self.writer) |writer| self.participant.destroyWriter(writer);
        self.allocator.destroy(self);
    }
};

const vtable = RawTopic.VTable{
    .publish = RawState.publish,
    .take = RawState.take,
    .deinit = RawState.deinit,
    .loan = RawState.loan,
    .publish_batch = RawState.publishBatch,
    .publish_batch_progress = RawState.publishBatchProgress,
    .take_view = RawState.takeView,
    .take_batch = RawState.takeBatch,
};

fn timestampNs(timestamp: ddsz.rtps.types.Timestamp) ?u64 {
    if (timestamp.seconds < 0 or (timestamp.seconds == 0 and timestamp.fraction == 0)) return null;
    return @as(u64, @intCast(timestamp.seconds)) * std.time.ns_per_s +
        ((@as(u64, timestamp.fraction) * std.time.ns_per_s) >> 32);
}
