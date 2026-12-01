//! Unified communication middleware.
//!
//! `Middleware` selects one backend and exposes a common raw/typed topic API:
//!
//! * `local` — shared-memory IPC topics from `packages/ipc` (optionally opened
//!   through the daemonless filesystem registry for cross-process peers)
//! * `dds` — `packages/ddsz` DDS participants
//! * `ros2` — `packages/ros2-client` nodes, using ROS 2 topic names/types
//!
//! Typed topics serialize with the ddsz CDR codec, so the same `T` works with
//! every backend.
const std = @import("std");
const ipc = @import("ipc");
const discovery = @import("discovery");
const ddsz = @import("ddsz");
const ros2 = @import("ros2_client");

pub const BackendKind = enum { local, dds, ros2 };

pub const Options = struct {
    backend: BackendKind = .local,
    /// ROS/DDS domain id.
    domain_id: u32 = 0,
    /// Local IPC discovery. `registry_dir` enables cross-process open/create;
    /// without it topics are process-local.
    registry_dir: ?[]const u8 = null,
    /// Optional UDS broker path for local IPC (used by older discovery mode).
    broker_path: ?[]const u8 = null,
    /// DDS/ROS 2 network interface.
    interface_ip: [4]u8 = .{ 0, 0, 0, 0 },
    receive_buffer_bytes: u32 = 8 * 1024 * 1024,
    /// ROS 2 node identity.
    node_namespace: []const u8 = "/",
    node_name: []const u8 = "commz",
    /// Enable the DDS local shared-memory fast path.
    dds_local_ipc: bool = true,
    /// Enable the same fast path for the ROS 2 backend. Off by default so
    /// external ROS 2 peers that do not use it still receive UDP/TCP data.
    ros2_local_ipc: bool = false,
};

pub const TopicSpec = struct {
    /// Local IPC name, DDS topic name, or ROS 2 topic name (absolute or
    /// relative to the ROS 2 node namespace).
    name: []const u8,
    /// DDS/ROS 2 type name. The local backend ignores it.
    type_name: []const u8 = "commz::msg::dds_::Raw_",
    qos: ipc.core.qos.Qos = .{},
    block_size: u64 = 4096,
    block_count: u64 = 256,
    ring_capacity: u64 = 64,
    max_subscribers: u32 = 8,
};

/// One received raw sample. `payload` is allocated with the caller's allocator.
pub const Received = struct {
    payload: []u8,
    timestamp_ns: ?u64 = null,
    sequence_number: ?i64 = null,
    publisher_gid: ?[16]u8 = null,
};

/// Backend-independent raw topic.
pub const RawTopic = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        publish: *const fn (ctx: *anyopaque, payload: []const u8) anyerror!void,
        take: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?Received,
        deinit: *const fn (ctx: *anyopaque) void,
    };

    pub fn publish(self: *RawTopic, payload: []const u8) !void {
        try self.vtable.publish(self.ctx, payload);
    }

    pub fn take(self: *RawTopic, allocator: std.mem.Allocator) !?Received {
        return self.vtable.take(self.ctx, allocator);
    }

    pub fn deinit(self: *RawTopic) void {
        self.vtable.deinit(self.ctx);
        self.* = undefined;
    }
};

/// Typed topic over a raw backend. Uses ddsz CDR encoding, so generated ROS
/// message types and hand-written ddsz types both work.
pub fn TypedTopic(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        raw: RawTopic,

        pub fn publish(self: *Self, value: T) !void {
            var buffer: std.ArrayList(u8) = .empty;
            defer buffer.deinit(self.allocator);
            _ = try ddsz.cdr.beginEncapsulated(self.allocator, &buffer, .cdr_le);
            var encoder = ddsz.cdr.Encoder.init(self.allocator, &buffer, .little);
            try encoder.write(value);
            try self.raw.publish(buffer.items);
        }

        pub fn take(self: *Self) !?T {
            const sample = (try self.raw.take(self.allocator)) orelse return null;
            defer self.allocator.free(sample.payload);
            const header = try ddsz.cdr.parseEncapsulation(sample.payload);
            var decoder = ddsz.cdr.Decoder.initWithVersion(
                sample.payload[ddsz.cdr.ENCAPSULATION_SIZE..],
                header.representation.endian(),
                header.representation.version(),
            );
            return try ddsz.cdr.decodeAlloc(&decoder, T, self.allocator);
        }

        pub fn deinit(self: *Self) void {
            self.raw.deinit();
            self.* = undefined;
        }
    };
}

pub const Middleware = struct {
    allocator: std.mem.Allocator,
    options: Options,
    backend: union(BackendKind) {
        local: LocalBackend,
        dds: DdsBackend,
        ros2: Ros2Backend,
    },

    pub fn init(allocator: std.mem.Allocator, options: Options) !Middleware {
        return switch (options.backend) {
            .local => .{
                .allocator = allocator,
                .options = options,
                .backend = .{ .local = .{} },
            },
            .dds => .{
                .allocator = allocator,
                .options = options,
                .backend = .{ .dds = try DdsBackend.init(allocator, options) },
            },
            .ros2 => .{
                .allocator = allocator,
                .options = options,
                .backend = .{ .ros2 = try Ros2Backend.init(allocator, options) },
            },
        };
    }

    pub fn deinit(self: *Middleware) void {
        switch (self.backend) {
            .local => {},
            .dds => |*backend| backend.deinit(),
            .ros2 => |*backend| backend.deinit(),
        }
        self.* = undefined;
    }

    /// Advance backend discovery/timers. Local IPC topics are lock-free and
    /// need no polling.
    pub fn step(self: *Middleware, timeout_ms: i32) !void {
        switch (self.backend) {
            .local => {},
            .dds => |*backend| try backend.participant.step(timeout_ms),
            .ros2 => |*backend| try backend.context.step(timeout_ms),
        }
    }

    pub fn createRawTopic(self: *Middleware, spec: TopicSpec) !RawTopic {
        return switch (self.backend) {
            .local => |*backend| backend.createRawTopic(self.allocator, self.options, spec),
            .dds => |*backend| backend.createRawTopic(self.allocator, spec),
            .ros2 => |*backend| backend.createRawTopic(self.allocator, spec),
        };
    }

    pub fn createTypedTopic(self: *Middleware, comptime T: type, spec: TopicSpec) !TypedTopic(T) {
        return .{
            .allocator = self.allocator,
            .raw = try self.createRawTopic(spec),
        };
    }
};

const LocalBackend = struct {
    fn createRawTopic(
        self: *LocalBackend,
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

const DdsBackend = struct {
    allocator: std.mem.Allocator,
    participant: *ddsz.Participant,

    fn init(allocator: std.mem.Allocator, options: Options) !DdsBackend {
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

    fn deinit(self: *DdsBackend) void {
        self.participant.stop();
        self.participant.deinit();
        self.allocator.destroy(self.participant);
    }

    fn createRawTopic(self: *DdsBackend, allocator: std.mem.Allocator, spec: TopicSpec) !RawTopic {
        const writer = try self.participant.createWriter(spec.name, spec.type_name, .{
            .qos = writerQos(spec.qos),
        });
        errdefer self.participant.destroyWriter(writer);
        const reader = try self.participant.createReader(spec.name, spec.type_name, .{
            .qos = readerQos(spec.qos),
        });
        errdefer self.participant.destroyReader(reader);

        const state = try allocator.create(DdsRawState);
        errdefer allocator.destroy(state);
        state.* = .{
            .allocator = allocator,
            .participant = self.participant,
            .writer = writer,
            .reader = reader,
        };
        return .{ .ctx = state, .vtable = &dds_vtable };
    }
};

const DdsRawState = struct {
    allocator: std.mem.Allocator,
    participant: *ddsz.Participant,
    writer: *ddsz.dds.participant.LocalWriter,
    reader: *ddsz.dds.participant.LocalReader,

    fn publish(ctx: *anyopaque, payload: []const u8) anyerror!void {
        const self: *DdsRawState = @ptrCast(@alignCast(ctx));
        try self.writer.write(payload);
    }

    fn take(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?Received {
        const self: *DdsRawState = @ptrCast(@alignCast(ctx));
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
        const self: *DdsRawState = @ptrCast(@alignCast(ctx));
        self.participant.destroyReader(self.reader);
        self.participant.destroyWriter(self.writer);
        self.allocator.destroy(self);
    }
};

const dds_vtable = RawTopic.VTable{
    .publish = DdsRawState.publish,
    .take = DdsRawState.take,
    .deinit = DdsRawState.deinit,
};

const Ros2Backend = struct {
    allocator: std.mem.Allocator,
    context: *ros2.Context,
    node: *ros2.Node,

    fn init(allocator: std.mem.Allocator, options: Options) !Ros2Backend {
        const context = try allocator.create(ros2.Context);
        errdefer allocator.destroy(context);
        context.* = try ros2.Context.init(allocator, .{
            .domain_id = options.domain_id,
            .name = options.node_name,
            .interface_ip = options.interface_ip,
            .receive_buffer_bytes = options.receive_buffer_bytes,
            .local_ipc = options.ros2_local_ipc,
        });
        errdefer context.deinit();
        const node = try allocator.create(ros2.Node);
        errdefer allocator.destroy(node);
        node.* = try context.newNode(
            try ros2.NodeName.init(options.node_namespace, options.node_name),
            .{
                .enable_rosout = false,
                .start_parameter_services = false,
                .enable_clock = false,
            },
        );
        return .{ .allocator = allocator, .context = context, .node = node };
    }

    fn deinit(self: *Ros2Backend) void {
        self.node.deinit();
        self.allocator.destroy(self.node);
        self.context.deinit();
        self.allocator.destroy(self.context);
    }

    fn createRawTopic(self: *Ros2Backend, allocator: std.mem.Allocator, spec: TopicSpec) !RawTopic {
        const allocator_ = self.context.allocator;
        const topic_name = try ros2TopicName(allocator_, spec.name);
        defer allocator_.free(topic_name);
        const participant = self.context.participant;
        const writer = try participant.createWriter(topic_name, spec.type_name, .{
            .qos = writerQos(spec.qos),
        });
        errdefer participant.destroyWriter(writer);
        const reader = try participant.createReader(topic_name, spec.type_name, .{
            .qos = readerQos(spec.qos),
        });
        errdefer participant.destroyReader(reader);

        const state = try allocator.create(DdsRawState);
        errdefer allocator.destroy(state);
        state.* = .{
            .allocator = allocator,
            .participant = participant,
            .writer = writer,
            .reader = reader,
        };
        return .{ .ctx = state, .vtable = &dds_vtable };
    }
};

fn ros2TopicName(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const trimmed = if (name.len != 0 and name[0] == '/') name[1..] else name;
    return std.fmt.allocPrint(allocator, "rt/{s}", .{trimmed});
}

fn writerQos(qos: ipc.core.qos.Qos) ddsz.dds.qos.WriterQos {
    return .{
        .reliability = .{ .kind = if (qos.reliability == .reliable) .reliable else .best_effort },
        .durability = .{ .kind = if (qos.durability == .transient_local) .transient_local else .volatile_ },
        .history = .{
            .kind = if (qos.history == .keep_all) .keep_all else .keep_last,
            .depth = @intCast(@min(qos.depth, std.math.maxInt(i32))),
        },
        .deadline = durationOrInfinite(qos.deadline_ns),
        .lifespan = durationOrInfinite(qos.lifespan_ns),
        .liveliness = .{
            .kind = if (qos.liveliness == .automatic) .automatic else .manual_by_participant,
            .lease_duration = durationOrInfinite(qos.liveliness_lease_ns),
        },
    };
}

fn readerQos(qos: ipc.core.qos.Qos) ddsz.dds.qos.ReaderQos {
    return .{
        .reliability = .{ .kind = if (qos.reliability == .reliable) .reliable else .best_effort },
        .durability = .{ .kind = if (qos.durability == .transient_local) .transient_local else .volatile_ },
        .history = .{
            .kind = if (qos.history == .keep_all) .keep_all else .keep_last,
            .depth = @intCast(@min(qos.depth, std.math.maxInt(i32))),
        },
        .deadline = durationOrInfinite(qos.deadline_ns),
        .liveliness = .{
            .kind = if (qos.liveliness == .automatic) .automatic else .manual_by_participant,
            .lease_duration = durationOrInfinite(qos.liveliness_lease_ns),
        },
    };
}

fn durationOrInfinite(ns: ?u64) ddsz.rtps.types.Duration {
    if (ns) |value| return ddsz.rtps.types.Duration.fromNanos(@intCast(value));
    return ddsz.rtps.types.Duration.infinite;
}
