const std = @import("std");
const ipc = @import("ipc");
pub const Loan = @import("loan.zig").Loan;
pub const ReceivedView = @import("view.zig").ReceivedView;

pub const BackendKind = enum { local, dds, ros2 };
pub const EndpointRole = enum { publisher, subscriber, duplex };

/// DDS and ROS 2 native mapping limits and same-host tuning.
pub const LocalIpcOptions = struct {
    registry_dir: ?[]const u8 = null,
    max_payload: u32 = 64 * 1024,
    block_budget: u64 = 64 * 1024 * 1024,
    total_budget: u64 = 256 * 1024 * 1024,
    zero_copy_threshold: u32 = 4096,
    lean: bool = false,
    grow: bool = false,
};

pub const Options = struct {
    backend: BackendKind = .local,
    /// ROS/DDS domain id.
    domain_id: u32 = 0,
    /// Local IPC discovery. `registry_dir` enables cross-process open/create;
    /// without it topics are process-local.
    registry_dir: ?[]const u8 = null,
    /// Optional UDS broker path for local IPC (used by older discovery mode).
    broker_path: ?[]const u8 = null,
    /// DDS/ROS 2 binds its IPv4 unicast sockets to this interface. The
    /// loopback default keeps discovery and user data on this host.
    /// Use 0.0.0.0 to select the interface on the multicast route.
    interface_ip: [4]u8 = .{ 127, 0, 0, 1 },
    receive_buffer_bytes: u32 = 8 * 1024 * 1024,
    /// Disable to drive discovery, timers and receive with Middleware.step.
    start_reactor: bool = true,
    /// Receive user data on the calling thread as well as the reactor.
    app_thread_data_poll: bool = true,
    local_ipc_options: LocalIpcOptions = .{},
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
    role: EndpointRole = .duplex,
    qos: ipc.core.qos.Qos = .{},
    /// Complete local IPC VMA admission limit, including metadata and pages.
    max_mapping_bytes: u64 = std.math.maxInt(u64),
    /// Local IPC queue tuning; SPSC requires exactly one publisher/subscriber.
    spsc: bool = false,
    track_stats: bool = true,
    block_size: u64 = 4096,
    block_count: u64 = 256,
    ring_capacity: u64 = 64,
    max_subscribers: u32 = 8,
    /// Local IPC inline payload limit. Views keep inline bytes stable across
    /// later takes. Zero stores every sample in a shared block.
    inline_max_bytes: u16 = 0,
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
        loan: ?*const fn (ctx: *anyopaque, max_payload: usize, native_only: bool) anyerror!?Loan = null,
        publish_batch: ?*const fn (ctx: *anyopaque, payloads: []const []const u8) anyerror!usize = null,
        publish_batch_progress: ?*const fn (ctx: *anyopaque, payloads: []const []const u8, accepted: *usize) anyerror!void = null,
        take_view: ?*const fn (ctx: *anyopaque) anyerror!?ReceivedView = null,
        take_batch: ?*const fn (ctx: *anyopaque, out: []ReceivedView) anyerror!usize = null,
    };

    pub fn publish(self: *RawTopic, payload: []const u8) !void {
        try self.vtable.publish(self.ctx, payload);
    }

    pub fn take(self: *RawTopic, allocator: std.mem.Allocator) !?Received {
        return self.vtable.take(self.ctx, allocator);
    }

    /// Reserve writable storage; DDS/ROS 2 may use a heap fallback.
    pub fn loan(self: *RawTopic, max_payload: usize) !Loan {
        const reserve = self.vtable.loan orelse return error.UnsupportedOperation;
        return (try reserve(self.ctx, max_payload, false)) orelse error.NoSpace;
    }

    /// Probe native shared memory without allocating a fallback buffer.
    pub fn tryLoan(self: *RawTopic, max_payload: usize) !?Loan {
        const reserve = self.vtable.loan orelse return null;
        return reserve(self.ctx, max_payload, true);
    }

    pub fn publishLoan(self: *RawTopic, sample: *Loan, length: usize) !void {
        if (sample.owner != self.ctx) return error.ForeignLoan;
        try sample.publish(length);
    }

    /// Returns the accepted prefix. On an error a backend may already have
    /// published earlier records, so callers must not blindly retry a batch.
    pub fn publishBatch(self: *RawTopic, payloads: []const []const u8) !usize {
        if (self.vtable.publish_batch) |publish_batch| return publish_batch(self.ctx, payloads);
        for (payloads) |payload| try self.publish(payload);
        return payloads.len;
    }

    /// Report the accepted prefix on success and on error. The count is a
    /// writer-side commit, independent of subscriber delivery.
    pub fn publishBatchProgress(self: *RawTopic, payloads: []const []const u8, accepted: *usize) !void {
        accepted.* = 0;
        if (self.vtable.publish_batch_progress) |publish_batch| return publish_batch(self.ctx, payloads, accepted);
        for (payloads) |payload| {
            try self.publish(payload);
            accepted.* += 1;
        }
    }

    pub fn takeView(self: *RawTopic) !?ReceivedView {
        const take_view = self.vtable.take_view orelse return error.UnsupportedOperation;
        return take_view(self.ctx);
    }

    /// On error, views acquired by this call are released. No active views
    /// may be present in out when this method is called.
    pub fn takeBatch(self: *RawTopic, out: []ReceivedView) !usize {
        const take_batch = self.vtable.take_batch orelse return error.UnsupportedOperation;
        return take_batch(self.ctx, out);
    }

    pub fn deinit(self: *RawTopic) void {
        self.vtable.deinit(self.ctx);
        self.* = undefined;
    }
};
