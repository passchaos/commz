//! Minimal local RPC over commz IPC topics.
//!
//! Two shared-memory topics form one service:
//!
//! - `request`: client -> server
//! - `reply`:   server -> client
//!
//! Request and reply payloads are `wire.RequestHeader`/`wire.ReplyHeader`
//! followed by the application payload. The header travels in the loan, so the
//! payload bytes remain in shared memory; only small headers are copied.
//! Payload validation for raw/Cap'n Proto/FlatBuffers is performed by
//! `codec.zig` before a handler runs.
//!
//! Streaming, cancel and capability are deferred and intentionally absent.

const std = @import("std");
const platform = @import("../platform.zig");
const abi = @import("../abi.zig");
const control = @import("../ipc/control.zig");
const posix = std.posix;
const topic_mod = @import("../shm/topic.zig");
const Topic = topic_mod.Topic;
const Publisher = topic_mod.Publisher;
const Subscriber = topic_mod.Subscriber;
const service_mod = @import("service.zig");
const wire = @import("wire.zig");
const codec = @import("codec.zig");
const broker_mod = @import("../discovery/broker.zig");
const fs_registry = @import("../discovery/fs_registry.zig");

pub const Error = error{
    InvalidState,
    InvalidService,
    MissingHandler,
    RequestTooLarge,
    ReplyTooLarge,
    ReplyTooSmall,
    OutputTooSmall,
    QueueFull,
    ReplyDropped,
    InvalidReply,
    InvalidRequest,
    DeadlineExceeded,
    ReplyQueueFull,
    NoReplyExpected,
} || topic_mod.Error;

pub const CallOptions = struct {
    codec: wire.Codec = .raw,
    timeout_ns: ?u64 = null,
    /// Spin duration before falling back to a blocking wait.
    spin_ns: u64 = 50_000,
};

pub const CallResult = struct {
    status: wire.Status,
    written: usize,
};

/// Zero-copy reply view. `payload` points into the shared-memory reply block;
/// call `release` when done.
pub const CallView = struct {
    status: wire.Status,
    payload: []const u8,
    sample: topic_mod.Received,
    /// False when this is a streamed chunk; call `receiveReplyChunk` again.
    is_final: bool = true,

    pub fn release(self: *CallView) void {
        self.sample.release();
    }
};

/// Zero-copy request loan. The caller writes the payload in shared memory and
/// calls `send`, avoiding the request copy performed by `sendRequest`.
pub const RequestLoan = struct {
    client: *Client,
    loan: topic_mod.Loan,
    request_id: u64,
    payload_len: usize,

    pub fn payload(self: *RequestLoan) []u8 {
        return self.loan.payload[0..self.payload_len];
    }

    pub fn send(self: *RequestLoan) Error!u64 {
        try self.loan.setLength(self.payload_len);
        try Client.publishLoan(&self.client.request_pub, &self.loan);
        return self.request_id;
    }
};

pub const Handler = *const fn (
    ctx: ?*anyopaque,
    call: *CallContext,
    request: []const u8,
    replies: *ReplySink,
) anyerror!void;

pub const HandlerEntry = struct {
    method: service_mod.Method,
    handler: Handler,
};

pub const CallContext = struct {
    method: service_mod.Method,
    deadline_ns: u64,
    /// The client used fire-and-forget; the handler must not reply.
    no_reply: bool = false,

    pub fn isExpired(self: *const CallContext) bool {
        return self.deadline_ns != 0 and platform.epochNanos() > self.deadline_ns;
    }
};

pub const ReplySink = struct {
    publisher: Publisher,
    request_id: u64,
    method_id: u32,
    codec_value: wire.Codec,
    finished: bool = false,
    /// Fire-and-forget request: staging a reply is an error.
    no_reply: bool = false,
    /// Reply loan staged by `sendFinal`/`sendError`. `serveOnce` publishes it
    /// only after releasing the request block: a direct single-block request
    /// topic must be free before the client can observe the reply and issue
    /// the next request.
    pending: ?topic_mod.Loan = null,

    pub fn sendFinal(self: *ReplySink, payload: []const u8) Error!void {
        if (self.finished) return error.InvalidState;
        if (self.no_reply) return error.NoReplyExpected;
        try self.stage(.ok, wire.ReplyFlags.final_reply, payload);
        self.finished = true;
    }

    /// Send one streamed reply chunk immediately. The handler may call this
    /// several times, then `sendFinal` for the last chunk. The client receives
    /// each chunk as a separate reply with the same request id.
    pub fn sendChunk(self: *ReplySink, payload: []const u8) Error!void {
        if (self.finished) return error.InvalidState;
        if (self.no_reply) return error.NoReplyExpected;
        try self.stage(.ok, wire.ReplyFlags.stream_chunk, payload);
        try self.flush();
    }

    pub fn sendError(self: *ReplySink, status: wire.Status, message: []const u8) Error!void {
        if (self.finished) return error.InvalidState;
        if (self.no_reply) return error.NoReplyExpected;
        try self.stage(status, wire.ReplyFlags.error_reply | wire.ReplyFlags.final_reply, message);
        self.finished = true;
    }

    /// Loan the reply payload directly. The handler writes `payload_len` bytes
    /// and returns; `flush` publishes the staged loan. This avoids the copy in
    /// `sendFinal` for large generated replies.
    pub fn loanFinal(self: *ReplySink, payload_len: usize) Error![]u8 {
        if (self.finished or self.pending != null) return error.InvalidState;
        if (self.no_reply) return error.NoReplyExpected;
        var loan = try self.publisher.loan();
        if (payload_len > loan.capacity()) {
            self.publisher.cancel(&loan);
            return error.ReplyTooLarge;
        }
        const header = wire.ReplyHeader{
            .flags = wire.ReplyFlags.final_reply,
            .status = @intFromEnum(wire.Status.ok),
            .codec = @intFromEnum(self.codec_value),
            .request_id = self.request_id,
            .method_id = self.method_id,
            .payload_len = @intCast(payload_len),
        };
        const block = loan.block orelse {
            self.publisher.cancel(&loan);
            return error.InvalidState;
        };
        @memcpy(block.metadata(), std.mem.asBytes(&header));
        try loan.setLength(payload_len);
        self.pending = loan;
        self.finished = true;
        return loan.payload[0..payload_len];
    }

    /// Drop a staged reply and allow an error reply to be staged instead.
    pub fn cancelPending(self: *ReplySink) void {
        if (self.pending) |*old| {
            self.publisher.cancel(old);
            self.pending = null;
        }
        self.finished = false;
    }

    fn stage(self: *ReplySink, status: wire.Status, flags: u16, payload: []const u8) Error!void {
        self.cancelPending();
        var loan = try self.publisher.loan();
        if (payload.len > loan.capacity()) {
            self.publisher.cancel(&loan);
            return error.ReplyTooLarge;
        }

        const header = wire.ReplyHeader{
            .flags = flags,
            .status = @intFromEnum(status),
            .codec = @intFromEnum(self.codec_value),
            .request_id = self.request_id,
            .method_id = self.method_id,
            .payload_len = @intCast(payload.len),
        };
        const block = loan.block orelse {
            self.publisher.cancel(&loan);
            return error.InvalidState;
        };
        @memcpy(block.metadata(), std.mem.asBytes(&header));
        @memcpy(loan.payload[0..payload.len], payload);
        try loan.setLength(payload.len);
        self.pending = loan;
    }

    /// Publish the staged reply. Called by the server after the request block
    /// has been released.
    pub fn flush(self: *ReplySink) Error!void {
        var loan = self.pending orelse return;
        self.pending = null;

        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            const result = self.publisher.publish(&loan) catch |err| {
                self.publisher.cancel(&loan);
                return err;
            };
            switch (result) {
                .published => return,
                .would_block => {
                    if (attempts >= 256) {
                        self.publisher.cancel(&loan);
                        return error.ReplyQueueFull;
                    }
                    platform.yieldNow();
                },
                else => return error.ReplyDropped,
            }
        }
    }
};

fn rpcTopicConfig(config: service_mod.Config) topic_mod.CreateConfig {
    return .{
        .block_size = config.block_size,
        .block_count = config.block_count,
        .ring_capacity = config.ring_capacity,
        .qos = config.qos,
        .spsc = config.spsc,
        .track_stats = config.track_stats,
    };
}

fn validateHandlers(descriptor: service_mod.Service, entries: []const HandlerEntry) !void {
    for (descriptor.methods) |method| {
        var found = false;
        for (entries) |entry| {
            if (entry.method.id == method.id) {
                found = true;
                break;
            }
        }
        if (!found) return error.MissingHandler;
    }
}

pub const Server = struct {
    allocator: std.mem.Allocator,
    descriptor: service_mod.Service,
    entries: []const HandlerEntry,
    context: ?*anyopaque,
    request_topic: *Topic,
    reply_topic: *Topic,
    request_sub: Subscriber,
    reply_pub: Publisher,
    spin_ns: u64,
    /// Set when this server registered the service with a discovery broker.
    broker_path: ?[]const u8 = null,
    registered: bool = false,
    /// Set when this server owns a filesystem-registry service.
    registry_dir: ?[]const u8 = null,
    owns_registry: bool = false,

    pub fn create(
        allocator: std.mem.Allocator,
        descriptor: service_mod.Service,
        entries: []const HandlerEntry,
        context: ?*anyopaque,
        config: service_mod.Config,
    ) !*Server {
        try descriptor.validate();
        if (descriptor.name.len + "/request".len > abi.max_name_len) return error.InvalidService;
        try config.qos.validate();
        try validateHandlers(descriptor, entries);

        const server = try allocator.create(Server);
        errdefer allocator.destroy(server);

        var request_name_buf: [abi.max_name_len]u8 = undefined;
        var reply_name_buf: [abi.max_name_len]u8 = undefined;
        const request_name = try std.fmt.bufPrint(request_name_buf[0..], "{s}/request", .{descriptor.name});
        const reply_name = try std.fmt.bufPrint(reply_name_buf[0..], "{s}/reply", .{descriptor.name});

        server.* = .{
            .allocator = allocator,
            .descriptor = descriptor,
            .entries = entries,
            .context = context,
            .request_topic = undefined,
            .reply_topic = undefined,
            .request_sub = undefined,
            .reply_pub = undefined,
            .spin_ns = config.spin_ns,
        };

        server.request_topic = try Topic.create(allocator, .{
            .name = request_name,
            .block_size = config.block_size,
            .block_count = config.block_count,
            .ring_capacity = config.ring_capacity,
            .qos = config.qos,
            .spsc = config.spsc,
            .track_stats = config.track_stats,
        });
        errdefer server.request_topic.deinit();

        server.reply_topic = try Topic.create(allocator, .{
            .name = reply_name,
            .block_size = config.block_size,
            .block_count = config.block_count,
            .ring_capacity = config.ring_capacity,
            .qos = config.qos,
            .spsc = config.spsc,
            .track_stats = config.track_stats,
        });
        errdefer server.reply_topic.deinit();

        server.request_sub = server.request_topic.subscriber();
        server.reply_pub = server.reply_topic.publisher();
        return server;
    }

    /// Register the request/reply topics with the discovery broker. Only the
    /// creating server should call this; opening servers attach instead.
    pub fn register(self: *Server, broker_path: []const u8) !void {
        if (self.registered) return error.AlreadyRegistered;
        const client = broker_mod.Client.init(broker_path);
        try client.registerTopic(self.request_topic);
        client.registerTopic(self.reply_topic) catch |err| {
            _ = client.unregister(self.request_topic.name()) catch {};
            return err;
        };
        self.broker_path = broker_path;
        self.registered = true;
    }

    /// Refresh the broker TTL for this server's topics.
    pub fn heartbeat(self: *Server) void {
        const path = self.broker_path orelse return;
        const client = broker_mod.Client.init(path);
        _ = client.heartbeat(self.request_topic.name()) catch false;
        _ = client.heartbeat(self.reply_topic.name()) catch false;
    }

    pub fn deinit(self: *Server) void {
        if (self.registered) {
            if (self.broker_path) |path| {
                const client = broker_mod.Client.init(path);
                _ = client.unregister(self.request_topic.name()) catch false;
                _ = client.unregister(self.reply_topic.name()) catch false;
            }
        }
        if (self.owns_registry) {
            if (self.registry_dir) |dir| {
                const registry = fs_registry.Registry.init(self.allocator, dir);
                _ = registry.remove(self.request_topic.name());
                _ = registry.remove(self.reply_topic.name());
            }
        }
        self.reply_topic.deinit();
        self.request_topic.deinit();
        self.allocator.destroy(self);
    }

    /// Create or open a service through the daemonless filesystem registry.
    /// The creator owns the registry entries; a second server attaches and
    /// work-shares requests (the service must have been created with
    /// `spsc = false` for multiple servers).
    pub fn createWithRegistry(
        allocator: std.mem.Allocator,
        descriptor: service_mod.Service,
        entries: []const HandlerEntry,
        context: ?*anyopaque,
        config: service_mod.Config,
        registry_dir: []const u8,
    ) !*Server {
        try descriptor.validate();
        if (descriptor.name.len + "/request".len > abi.max_name_len) return error.InvalidService;
        try config.qos.validate();
        try validateHandlers(descriptor, entries);

        var request_name_buf: [abi.max_name_len]u8 = undefined;
        var reply_name_buf: [abi.max_name_len]u8 = undefined;
        const request_name = try std.fmt.bufPrint(request_name_buf[0..], "{s}/request", .{descriptor.name});
        const reply_name = try std.fmt.bufPrint(reply_name_buf[0..], "{s}/reply", .{descriptor.name});

        const registry = fs_registry.Registry.init(allocator, registry_dir);
        const request = try registry.createOrOpen(request_name, rpcTopicConfig(config));
        errdefer request.topic.deinit();
        const reply = try registry.createOrOpen(reply_name, rpcTopicConfig(config));
        errdefer reply.topic.deinit();

        if (request.created != reply.created) {
            if (request.created) _ = registry.remove(request_name);
            if (reply.created) _ = registry.remove(reply_name);
            return error.IncompatibleService;
        }
        if (!request.created and request.topic.header.flags & abi.Flags.spsc != 0) {
            request.topic.deinit();
            reply.topic.deinit();
            return error.IncompatibleService;
        }

        const server = try allocator.create(Server);
        server.* = .{
            .allocator = allocator,
            .descriptor = descriptor,
            .entries = entries,
            .context = context,
            .request_topic = request.topic,
            .reply_topic = reply.topic,
            .request_sub = request.topic.subscriber(),
            .reply_pub = reply.topic.publisher(),
            .spin_ns = config.spin_ns,
            .registry_dir = registry_dir,
            .owns_registry = request.created,
        };
        return server;
    }

    /// Open an existing filesystem-registry service. The caller must use
    /// `spsc = false` when more than one server will serve the service.
    pub fn openWithRegistry(
        allocator: std.mem.Allocator,
        descriptor: service_mod.Service,
        entries: []const HandlerEntry,
        context: ?*anyopaque,
        config: service_mod.Config,
        registry_dir: []const u8,
    ) !*Server {
        try descriptor.validate();
        if (descriptor.name.len + "/request".len > abi.max_name_len) return error.InvalidService;
        try config.qos.validate();
        try validateHandlers(descriptor, entries);

        var request_name_buf: [abi.max_name_len]u8 = undefined;
        var reply_name_buf: [abi.max_name_len]u8 = undefined;
        const request_name = try std.fmt.bufPrint(request_name_buf[0..], "{s}/request", .{descriptor.name});
        const reply_name = try std.fmt.bufPrint(reply_name_buf[0..], "{s}/reply", .{descriptor.name});

        const registry = fs_registry.Registry.init(allocator, registry_dir);
        const request = (try registry.open(request_name)) orelse return error.ServiceNotFound;
        errdefer request.deinit();
        const reply = (try registry.open(reply_name)) orelse return error.ServiceNotFound;
        errdefer reply.deinit();
        if (request.header.flags & abi.Flags.spsc != 0) {
            request.deinit();
            reply.deinit();
            return error.IncompatibleService;
        }

        const server = try allocator.create(Server);
        server.* = .{
            .allocator = allocator,
            .descriptor = descriptor,
            .entries = entries,
            .context = context,
            .request_topic = request,
            .reply_topic = reply,
            .request_sub = request.subscriber(),
            .reply_pub = reply.publisher(),
            .spin_ns = config.spin_ns,
        };
        return server;
    }

    /// Open an existing service through the discovery broker and attach both
    /// topics. Multiple servers can open the same service when the creator
    /// used `spsc = false`; requests are work-shared and replies are filtered
    /// by request id on the client side.
    pub fn open(
        allocator: std.mem.Allocator,
        descriptor: service_mod.Service,
        entries: []const HandlerEntry,
        context: ?*anyopaque,
        config: service_mod.Config,
        broker_path: []const u8,
    ) !*Server {
        try descriptor.validate();
        if (descriptor.name.len + "/request".len > abi.max_name_len) return error.InvalidService;
        try config.qos.validate();
        try validateHandlers(descriptor, entries);

        var request_name_buf: [abi.max_name_len]u8 = undefined;
        var reply_name_buf: [abi.max_name_len]u8 = undefined;
        const request_name = try std.fmt.bufPrint(request_name_buf[0..], "{s}/request", .{descriptor.name});
        const reply_name = try std.fmt.bufPrint(reply_name_buf[0..], "{s}/reply", .{descriptor.name});

        const client = broker_mod.Client.init(broker_path);
        var request_offer = (try client.lookup(request_name)) orelse return error.ServiceNotFound;
        var reply_offer = (try client.lookup(reply_name)) orelse {
            request_offer.close();
            return error.ServiceNotFound;
        };

        const request_topic = Topic.attach(allocator, request_offer.fd, config.qos) catch |err| {
            reply_offer.close();
            return err;
        };
        request_offer.fd = -1;
        const reply_topic = Topic.attach(allocator, reply_offer.fd, config.qos) catch |err| {
            request_topic.deinit();
            return err;
        };
        reply_offer.fd = -1;

        if (request_topic.header.flags & abi.Flags.spsc != 0) {
            reply_topic.deinit();
            request_topic.deinit();
            return error.IncompatibleService;
        }

        const server = try allocator.create(Server);
        server.* = .{
            .allocator = allocator,
            .descriptor = descriptor,
            .entries = entries,
            .context = context,
            .request_topic = request_topic,
            .reply_topic = reply_topic,
            .request_sub = request_topic.subscriber(),
            .reply_pub = reply_topic.publisher(),
            .spin_ns = config.spin_ns,
        };
        return server;
    }

    /// Send the two segment descriptors in request, reply order.
    pub fn offerTo(self: *Server, connection: *control.Connection) !void {
        self.request_topic.markShared();
        self.reply_topic.markShared();
        try sendTopicOffer(connection, self.request_topic);
        try sendTopicOffer(connection, self.reply_topic);
    }

    /// Serve one request. Returns false when `timeout_ns` expires without a
    /// request.
    pub fn serveOnce(self: *Server, timeout_ns: ?u64) !bool {
        var entry = (try self.request_sub.takeSpinBlocking(timeout_ns, self.spin_ns)) orelse return false;

        var replies = ReplySink{
            .publisher = self.reply_pub,
            .request_id = 0,
            .method_id = 0,
            .codec_value = .raw,
        };

        const request_block = entry.block orelse {
            _ = self.request_topic.segment.header.dropped_count.fetchAdd(1, .acq_rel);
            entry.release();
            return true;
        };
        const header = std.mem.bytesToValue(
            wire.RequestHeader,
            request_block.metadataConst()[0..wire.metadata_bytes],
        );
        const payload = entry.payload;
        replies.request_id = header.request_id;
        replies.method_id = header.method_id;
        replies.no_reply = header.flags & wire.RequestFlags.no_reply != 0;

        header.validate(payload.len) catch {
            self.sendStatus(&replies, .invalid_request);
            entry.release();
            replies.flush() catch {};
            return true;
        };

        // Server-side rejection. The coarse clock is within one tick of the
        // exact monotonic clock, so requests far from the deadline are decided
        // without an exact clock read; requests near the boundary pay for the
        // exact comparison. The client still enforces the deadline when it
        // waits for the reply.
        if (header.deadline_ns != 0) {
            const deadline = header.deadline_ns;
            const coarse = platform.coarseMonotonicNanos();
            const expired = if (coarse > deadline and coarse - deadline > coarse_slack_ns)
                true
            else if (deadline > coarse and deadline - coarse > coarse_slack_ns)
                false
            else
                platform.monotonicNanos() > deadline;
            if (expired) {
                self.sendStatus(&replies, .deadline_exceeded);
                entry.release();
                replies.flush() catch {};
                return true;
            }
        }

        // The handler reads the request payload, so the request block can only
        // be released after dispatch. The reply is staged, not published, so
        // the release happens before the client can observe the reply and
        // reuse the request block.
        self.dispatch(header, payload, &replies) catch |err| {
            entry.release();
            return err;
        };
        if (replies.no_reply) {
            replies.cancelPending();
            entry.release();
            return true;
        }
        entry.release();
        try replies.flush();
        return true;
    }

    pub fn serve(self: *Server, count: usize, timeout_ns: ?u64) !usize {
        var served: usize = 0;
        while (served < count) : (served += 1) {
            if (!try self.serveOnce(timeout_ns)) break;
        }
        return served;
    }

    fn dispatch(self: *Server, header: wire.RequestHeader, payload: []const u8, replies: *ReplySink) !void {
        const method = self.descriptor.findMethod(header.method_id) orelse {
            self.sendStatus(replies, .method_not_found);
            return;
        };

        const codec_value = header.codecValue() catch {
            self.sendStatus(replies, .codec_invalid);
            return;
        };
        replies.codec_value = codec_value;
        codec.validate(codec_value, payload) catch {
            self.sendStatus(replies, .codec_invalid);
            return;
        };

        var handler_fn: ?Handler = null;
        for (self.entries) |entry| {
            if (entry.method.id == method.id) {
                handler_fn = entry.handler;
                break;
            }
        }
        const handler = handler_fn orelse {
            self.sendStatus(replies, .method_not_found);
            return;
        };

        var call = CallContext{
            .method = method,
            .deadline_ns = header.deadline_ns,
            .no_reply = replies.no_reply,
        };

        handler(self.context, &call, payload, replies) catch |err| {
            // A handler may have staged a reply loan before failing; drop it
            // so the error reply can be staged instead.
            replies.cancelPending();
            if (call.isExpired()) {
                replies.sendError(.deadline_exceeded, "deadline") catch {};
            } else {
                replies.sendError(.handler_error, @errorName(err)) catch {};
            }
            return;
        };

        if (!replies.finished and !replies.no_reply) {
            if (call.isExpired()) {
                replies.sendError(.deadline_exceeded, "deadline") catch {};
            } else {
                replies.sendFinal("") catch {};
            }
        }
    }

    fn sendStatus(self: *Server, replies: *ReplySink, status: wire.Status) void {
        _ = self;
        replies.codec_value = .raw;
        replies.sendError(status, @tagName(status)) catch {};
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    request_topic: *Topic,
    reply_topic: *Topic,
    owns_topics: bool,
    request_pub: Publisher,
    reply_sub: Subscriber,
    /// Plain counter: the request/reply topics are SPSC, so a `Client` is
    /// single-threaded like its `Publisher`.
    next_request_id: u64 = 0,
    /// Absolute deadline of the most recent request, reused by
    /// `receiveReply`/`receiveReplyView` so the common path needs one clock
    /// read per wait instead of two. `last_request_id` guards the reuse for
    /// out-of-order receives.
    last_request_id: u64 = 0,
    last_deadline_ns: u64 = 0,
    options: CallOptions,

    /// Borrow topics owned by a same-process `Server`.
    pub fn initFromServer(
        allocator: std.mem.Allocator,
        server: *Server,
        options: CallOptions,
    ) !*Client {
        return init(allocator, server.request_topic, server.reply_topic, false, options);
    }

    /// Receive request and reply offers in that order and own the resulting
    /// topics.
    pub fn attachFromOffers(
        allocator: std.mem.Allocator,
        connection: *control.Connection,
        options: CallOptions,
    ) !*Client {
        var offers: [2]control.Offer = undefined;
        var received: usize = 0;
        errdefer {
            for (offers[0..received]) |*offer| offer.close();
        }
        while (received < offers.len) : (received += 1) {
            offers[received] = try connection.receiveOffer();
        }

        const expected_suffixes = [_][]const u8{ "/request", "/reply" };
        for (&offers, expected_suffixes) |offer, suffix| {
            if (!std.mem.endsWith(u8, offer.name(), suffix)) return error.InvalidService;
        }

        var topics: [2]*Topic = undefined;
        var created: usize = 0;
        errdefer {
            for (topics[0..created]) |topic| topic.deinit();
        }
        while (created < topics.len) : (created += 1) {
            topics[created] = try Topic.attach(allocator, offers[created].fd, .{ .overflow = .block });
            offers[created].fd = -1;
        }
        return init(allocator, topics[0], topics[1], true, options);
    }

    /// Open an existing RPC service through the discovery broker. The caller
    /// owns the attached request/reply topics.
    pub fn open(
        allocator: std.mem.Allocator,
        service_name: []const u8,
        broker_path: []const u8,
        options: CallOptions,
    ) !*Client {
        var request_name_buf: [abi.max_name_len]u8 = undefined;
        var reply_name_buf: [abi.max_name_len]u8 = undefined;
        const request_name = try std.fmt.bufPrint(request_name_buf[0..], "{s}/request", .{service_name});
        const reply_name = try std.fmt.bufPrint(reply_name_buf[0..], "{s}/reply", .{service_name});

        const client = broker_mod.Client.init(broker_path);
        var request_offer = (try client.lookup(request_name)) orelse return error.ServiceNotFound;
        var reply_offer = (try client.lookup(reply_name)) orelse {
            request_offer.close();
            return error.ServiceNotFound;
        };

        const request_topic = Topic.attach(allocator, request_offer.fd, .{ .overflow = .block }) catch |err| {
            reply_offer.close();
            return err;
        };
        request_offer.fd = -1;
        const reply_topic = Topic.attach(allocator, reply_offer.fd, .{ .overflow = .block }) catch |err| {
            request_topic.deinit();
            return err;
        };
        reply_offer.fd = -1;
        return init(allocator, request_topic, reply_topic, true, options);
    }

    /// Open an existing filesystem-registry service.
    pub fn openWithRegistry(
        allocator: std.mem.Allocator,
        service_name: []const u8,
        registry_dir: []const u8,
        options: CallOptions,
    ) !*Client {
        var request_name_buf: [abi.max_name_len]u8 = undefined;
        var reply_name_buf: [abi.max_name_len]u8 = undefined;
        const request_name = try std.fmt.bufPrint(request_name_buf[0..], "{s}/request", .{service_name});
        const reply_name = try std.fmt.bufPrint(reply_name_buf[0..], "{s}/reply", .{service_name});

        const registry = fs_registry.Registry.init(allocator, registry_dir);
        const request = (try registry.open(request_name)) orelse return error.ServiceNotFound;
        errdefer request.deinit();
        const reply = (try registry.open(reply_name)) orelse return error.ServiceNotFound;
        errdefer reply.deinit();
        return init(allocator, request, reply, true, options);
    }

    fn init(
        allocator: std.mem.Allocator,
        request_topic: *Topic,
        reply_topic: *Topic,
        owns_topics: bool,
        options: CallOptions,
    ) !*Client {
        const client = try allocator.create(Client);
        client.* = .{
            .allocator = allocator,
            .request_topic = request_topic,
            .reply_topic = reply_topic,
            .owns_topics = owns_topics,
            .request_pub = request_topic.publisher(),
            .reply_sub = reply_topic.subscriber(),
            // Multiple clients share one reply topic. Seed the high 32 bits
            // so request ids do not collide across clients.
            .next_request_id = @as(u64, platform.randomU32()) << 32,
            .options = options,
        };
        return client;
    }

    pub fn deinit(self: *Client) void {
        if (self.owns_topics) {
            self.reply_topic.deinit();
            self.request_topic.deinit();
        }
        self.allocator.destroy(self);
    }

    /// Loan a request block and write the header, leaving the payload region
    /// for the caller. Call `RequestLoan.send` when the payload is ready.
    pub fn loanRequest(self: *Client, method_id: u32, payload_len: usize) Error!RequestLoan {
        self.next_request_id +%= 1;
        const request_id = self.next_request_id;
        const deadline_ns: u64 = if (self.options.timeout_ns) |timeout|
            deadlineAfter(timeout)
        else
            0;

        var loan = try self.request_pub.loan();
        if (payload_len > loan.capacity()) {
            self.request_pub.cancel(&loan);
            return error.RequestTooLarge;
        }

        const block = loan.block orelse {
            self.request_pub.cancel(&loan);
            return error.InvalidState;
        };
        const header = wire.RequestHeader{
            .method_id = method_id,
            .codec = @intFromEnum(self.options.codec),
            .request_id = request_id,
            .deadline_ns = deadline_ns,
        };
        @memcpy(block.metadata(), std.mem.asBytes(&header));
        self.last_request_id = request_id;
        self.last_deadline_ns = deadline_ns;
        return .{
            .client = self,
            .loan = loan,
            .request_id = request_id,
            .payload_len = payload_len,
        };
    }

    /// Publish a request and return its id. The caller must separately receive
    /// the reply (or use `call`).
    pub fn sendRequest(self: *Client, method_id: u32, payload: []const u8) Error!u64 {
        self.next_request_id +%= 1;
        const request_id = self.next_request_id;
        const deadline_ns: u64 = if (self.options.timeout_ns) |timeout|
            deadlineAfter(timeout)
        else
            0;

        var loan = try self.request_pub.loan();
        if (payload.len > loan.capacity()) {
            self.request_pub.cancel(&loan);
            return error.RequestTooLarge;
        }

        const block = loan.block orelse {
            self.request_pub.cancel(&loan);
            return error.InvalidState;
        };
        const header = wire.RequestHeader{
            .method_id = method_id,
            .codec = @intFromEnum(self.options.codec),
            .request_id = request_id,
            .deadline_ns = deadline_ns,
        };
        @memcpy(block.metadata(), std.mem.asBytes(&header));
        @memcpy(loan.payload[0..payload.len], payload);
        try loan.setLength(payload.len);
        self.last_request_id = request_id;
        self.last_deadline_ns = deadline_ns;
        try publishLoan(&self.request_pub, &loan);
        return request_id;
    }

    /// Publish a request without waiting for a reply. The server still
    /// dispatches the handler, but a reply is neither expected nor sent.
    pub fn sendRequestFireAndForget(self: *Client, method_id: u32, payload: []const u8) Error!void {
        self.next_request_id +%= 1;
        const request_id = self.next_request_id;
        var loan = try self.request_pub.loan();
        if (payload.len > loan.capacity()) {
            self.request_pub.cancel(&loan);
            return error.RequestTooLarge;
        }
        const block = loan.block orelse {
            self.request_pub.cancel(&loan);
            return error.InvalidState;
        };
        const header = wire.RequestHeader{
            .flags = wire.RequestFlags.no_reply,
            .method_id = method_id,
            .codec = @intFromEnum(self.options.codec),
            .request_id = request_id,
            .deadline_ns = 0,
        };
        @memcpy(block.metadata(), std.mem.asBytes(&header));
        @memcpy(loan.payload[0..payload.len], payload);
        try loan.setLength(payload.len);
        try publishLoan(&self.request_pub, &loan);
    }

    /// Receive one reply chunk. `is_final` is false for a streamed chunk; the
    /// caller must release the view and call again with the same request id.
    pub fn receiveReplyChunk(self: *Client, request_id: u64, timeout_ns: ?u64) Error!CallView {
        const deadline_ns = self.replyDeadline(request_id, timeout_ns);
        while (true) {
            const remaining = remainingUntil(deadline_ns) catch return error.DeadlineExceeded;
            var entry = (try self.reply_sub.takeSpinBlocking(remaining, self.options.spin_ns)) orelse
                return error.DeadlineExceeded;

            const parsed = self.parseReply(&entry) orelse {
                entry.release();
                continue;
            };
            if (parsed.header.request_id != request_id) {
                entry.release();
                continue;
            }
            return .{
                .status = parsed.header.statusValue(),
                .payload = parsed.payload,
                .sample = entry,
                .is_final = parsed.header.isFinal(),
            };
        }
    }

    /// Receive the final reply for `request_id`.
    pub fn receiveReply(self: *Client, request_id: u64, out: []u8, timeout_ns: ?u64) Error!CallResult {
        const deadline_ns = self.replyDeadline(request_id, timeout_ns);
        while (true) {
            const remaining = remainingUntil(deadline_ns) catch return error.DeadlineExceeded;
            var entry = (try self.reply_sub.takeSpinBlocking(remaining, self.options.spin_ns)) orelse return error.DeadlineExceeded;
            defer entry.release();

            const parsed = self.parseReply(&entry) orelse continue;
            if (parsed.header.request_id != request_id) continue;
            if (!parsed.header.isChunk()) {
                return self.copyResult(parsed, out);
            }
            // Streamed chunk: append it and keep receiving.
            if (parsed.payload.len > out.len) return error.OutputTooSmall;
            @memcpy(out[0..parsed.payload.len], parsed.payload);
            var written = parsed.payload.len;
            while (true) {
                const next_remaining = remainingUntil(deadline_ns) catch return error.DeadlineExceeded;
                var next_entry = (try self.reply_sub.takeSpinBlocking(next_remaining, self.options.spin_ns)) orelse
                    return error.DeadlineExceeded;
                const next = self.parseReply(&next_entry) orelse {
                    next_entry.release();
                    continue;
                };
                if (next.header.request_id != request_id) {
                    next_entry.release();
                    continue;
                }
                defer next_entry.release();
                if (next.payload.len > out.len - written) return error.OutputTooSmall;
                @memcpy(out[written..][0..next.payload.len], next.payload);
                written += next.payload.len;
                if (!next.header.isChunk()) {
                    return .{ .status = next.header.statusValue(), .written = written };
                }
            }
        }
    }

    pub fn call(self: *Client, method_id: u32, payload: []const u8, out: []u8, timeout_ns: ?u64) Error!CallResult {
        const previous_timeout = self.options.timeout_ns;
        self.options.timeout_ns = timeout_ns orelse previous_timeout;
        defer self.options.timeout_ns = previous_timeout;

        const request_id = try self.sendRequest(method_id, payload);
        return self.receiveReply(request_id, out, timeout_ns);
    }

    /// Receive the final reply without copying it out of shared memory.
    pub fn receiveReplyView(self: *Client, request_id: u64, timeout_ns: ?u64) Error!CallView {
        const deadline_ns = self.replyDeadline(request_id, timeout_ns);
        while (true) {
            const remaining = remainingUntil(deadline_ns) catch return error.DeadlineExceeded;
            var entry = (try self.reply_sub.takeSpinBlocking(remaining, self.options.spin_ns)) orelse
                return error.DeadlineExceeded;

            const parsed = self.parseReply(&entry) orelse {
                entry.release();
                continue;
            };
            if (parsed.header.request_id != request_id or parsed.header.isChunk()) {
                entry.release();
                continue;
            }
            return .{
                .status = parsed.header.statusValue(),
                .payload = parsed.payload,
                .sample = entry,
                .is_final = true,
            };
        }
    }

    /// Zero-copy `call` variant. The caller must release the returned view.
    pub fn callView(self: *Client, method_id: u32, payload: []const u8, timeout_ns: ?u64) Error!CallView {
        const previous_timeout = self.options.timeout_ns;
        self.options.timeout_ns = timeout_ns orelse previous_timeout;
        defer self.options.timeout_ns = previous_timeout;

        const request_id = try self.sendRequest(method_id, payload);
        return self.receiveReplyView(request_id, timeout_ns);
    }

    const ParsedReply = struct {
        header: wire.ReplyHeader,
        payload: []const u8,
    };

    fn parseReply(self: *Client, entry: *const topic_mod.Received) ?ParsedReply {
        _ = self;
        const block = entry.block orelse return null;
        const header = std.mem.bytesToValue(
            wire.ReplyHeader,
            block.metadataConst()[0..wire.metadata_bytes],
        );
        const payload = entry.payload;
        header.validate(payload.len) catch return null;
        const codec_value = header.codecValue() catch return null;
        codec.validate(codec_value, payload) catch return null;
        return .{ .header = header, .payload = payload };
    }

    fn copyResult(self: *Client, parsed: ParsedReply, out: []u8) Error!CallResult {
        _ = self;
        if (parsed.payload.len > out.len) return error.OutputTooSmall;
        @memcpy(out[0..parsed.payload.len], parsed.payload);
        return .{
            .status = parsed.header.statusValue(),
            .written = parsed.payload.len,
        };
    }

    fn publishLoan(publisher: *Publisher, loan: *topic_mod.Loan) Error!void {
        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            const result = publisher.publish(loan) catch |err| {
                publisher.cancel(loan);
                return err;
            };
            switch (result) {
                .published => return,
                .would_block => {
                    if (attempts >= 256) {
                        publisher.cancel(loan);
                        return error.QueueFull;
                    }
                    platform.yieldNow();
                },
                else => return error.QueueFull,
            }
        }
    }

    /// Reuse the request deadline when the caller passes the client's
    /// configured timeout; otherwise compute a fresh absolute deadline.
    fn replyDeadline(self: *Client, request_id: u64, timeout_ns: ?u64) u64 {
        const timeout = timeout_ns orelse return 0;
        if (request_id == self.last_request_id and self.last_deadline_ns != 0) {
            if (self.options.timeout_ns) |configured| {
                if (timeout == configured) return self.last_deadline_ns;
            }
        }
        return deadlineAfter(timeout);
    }
};

/// Conservative bound on how far `CLOCK_MONOTONIC_COARSE` can lag the exact
/// monotonic clock (one tick plus update latency; measured under 2 ms here).
const coarse_slack_ns: u64 = 8_000_000;

/// Absolute deadline for a relative timeout. Large timeouts use the coarse
/// clock so the send path avoids an exact clock read; the deadline can be up
/// to `coarse_slack_ns` early, which only shortens the wait. Short timeouts
/// use the exact clock.
fn deadlineAfter(timeout_ns: u64) u64 {
    const now = if (timeout_ns > 2 * coarse_slack_ns)
        platform.coarseMonotonicNanos()
    else
        platform.epochNanos();
    return now + timeout_ns;
}

/// Remaining time until an absolute deadline. Zero means wait forever.
/// Deadlines farther than `coarse_slack_ns` use the coarse clock; near the
/// boundary the exact clock decides.
fn remainingUntil(deadline_ns: u64) Error!?u64 {
    if (deadline_ns == 0) return null;
    const coarse = platform.coarseMonotonicNanos();
    if (deadline_ns > coarse and deadline_ns - coarse > coarse_slack_ns) {
        return deadline_ns - coarse;
    }
    const now = platform.epochNanos();
    if (now >= deadline_ns) return error.DeadlineExceeded;
    return deadline_ns - now;
}

fn sendTopicOffer(connection: *control.Connection, topic: *Topic) !void {
    const header = topic.segment.header;
    const layout = try abi.Layout.compute(
        header.block_size,
        header.block_count,
        header.ring_capacity,
        header.max_subscribers,
        header.history_depth,
        header.user_header_bytes,
        header.payload_alignment,
        std.heap.page_size_min,
    );
    var message = try control.ControlMessage.initOffer(
        topic.name(),
        topic.segmentId(),
        layout,
        header.block_size,
        header.block_count,
        header.ring_capacity,
        header.generation,
    );
    message.setFanout(header.max_subscribers, header.history_depth);
    message.setPayloadLayout(header.user_header_bytes, header.payload_alignment);
    try connection.sendOffer(message, topic.segmentFd());
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_methods = [_]service_mod.Method{
    .{ .id = 1, .name = "echo" },
    .{ .id = 2, .name = "slow" },
    .{ .id = 3, .name = "boom" },
    .{ .id = 4, .name = "stream" },
};

const test_service = service_mod.Service{
    .name = "test",
    .interface_id = 0xCAFE,
    .methods = &test_methods,
};

fn echoHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    try replies.sendFinal(request);
}

fn slowHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    _ = request;
    platform.sleepNanos(2_000_000);
    try replies.sendFinal("slow");
}

fn errorHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    _ = request;
    _ = replies;
    return error.Boom;
}

fn streamHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    _ = request;
    try replies.sendChunk("a");
    try replies.sendChunk("b");
    try replies.sendFinal("c");
}

const test_handlers = [_]HandlerEntry{
    .{ .method = test_methods[0], .handler = echoHandler },
    .{ .method = test_methods[1], .handler = slowHandler },
    .{ .method = test_methods[2], .handler = errorHandler },
    .{ .method = test_methods[3], .handler = streamHandler },
};

fn makePair() !struct { server: *Server, client: *Client } {
    const server = try Server.create(
        std.testing.allocator,
        test_service,
        &test_handlers,
        null,
        .{ .block_size = 512, .block_count = 32, .ring_capacity = 16 },
    );
    errdefer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 1_000_000 });
    return .{ .server = server, .client = client };
}

test "rpc: unary echo call round trip" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(1, "ping");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.ok, result.status);
    try std.testing.expectEqual(@as(usize, 4), result.written);
    try std.testing.expectEqualStrings("ping", out[0..4]);
}

test "rpc: callView returns a zero-copy reply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(1, "ping");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    var view = try pair.client.receiveReplyView(id, 1_000_000);
    defer view.release();
    try std.testing.expectEqual(wire.Status.ok, view.status);
    try std.testing.expectEqualStrings("ping", view.payload);
}

fn loanFinalHandler(
    ctx: ?*anyopaque,
    call: *CallContext,
    request: []const u8,
    replies: *ReplySink,
) !void {
    _ = ctx;
    _ = call;
    _ = request;
    const out = try replies.loanFinal(4);
    @memcpy(out, "loan");
}

test "rpc: loanFinal writes the reply directly into the loan" {
    const method = service_mod.Method{ .id = 1, .name = "loan" };
    const methods = [_]service_mod.Method{method};
    const service = service_mod.Service{
        .name = "rpc-loan-final",
        .interface_id = 2,
        .methods = &methods,
    };
    const handlers = [_]HandlerEntry{.{ .method = method, .handler = loanFinalHandler }};
    const server = try Server.create(std.testing.allocator, service, &handlers, null, .{
        .block_size = 512,
        .block_count = 4,
        .ring_capacity = 4,
    });
    defer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 1_000_000 });
    defer client.deinit();

    const id = try client.sendRequest(1, "x");
    try std.testing.expect(try server.serveOnce(1_000_000));
    var view = try client.receiveReplyView(id, 1_000_000);
    defer view.release();
    try std.testing.expectEqual(wire.Status.ok, view.status);
    try std.testing.expectEqualStrings("loan", view.payload);
}

test "rpc: loanRequest writes the payload in shared memory" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    var request = try pair.client.loanRequest(1, 4);
    @memcpy(request.payload()[0..4], "ping");
    const id = try request.send();
    try std.testing.expect(try pair.server.serveOnce(1_000_000));

    var view = try pair.client.receiveReplyView(id, 1_000_000);
    defer view.release();
    try std.testing.expectEqual(wire.Status.ok, view.status);
    try std.testing.expectEqualStrings("ping", view.payload);
}

test "rpc: method not found produces an error reply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    var out: [64]u8 = undefined;
    const missing = try pair.client.sendRequest(99, "x");
    _ = try pair.server.serveOnce(1_000_000);
    const missing_result = try pair.client.receiveReply(missing, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.method_not_found, missing_result.status);
}

test "rpc: handler error is reported as handler_error" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(3, "x");
    _ = try pair.server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.handler_error, result.status);
}

test "rpc: expired request is rejected by the server" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    pair.client.options.timeout_ns = 0;
    const id = try pair.client.sendRequest(1, "x");
    platform.sleepNanos(1_000);
    _ = try pair.server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.deadline_exceeded, result.status);
}

test "rpc: client receive timeout returns DeadlineExceeded" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    _ = try pair.client.sendRequest(1, "x");
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.DeadlineExceeded, pair.client.receiveReply(1, &out, 1_000));
}

test "rpc: malformed Cap'n Proto payload is rejected" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    pair.client.options.codec = .capnp;
    const id = try pair.client.sendRequest(1, "not capnp");
    _ = try pair.server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.codec_invalid, result.status);
}

test "rpc: oversized request is rejected before publish" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    var payload: [1024]u8 = [_]u8{0} ** 1024;
    try std.testing.expectError(error.RequestTooLarge, pair.client.sendRequest(1, &payload));
}

test "rpc: direct single-block topics serve sequential calls" {
    const server = try Server.create(
        std.testing.allocator,
        test_service,
        &test_handlers,
        null,
        .{
            .block_size = 512,
            .block_count = 1,
            .ring_capacity = 8,
            .spsc = true,
            .track_stats = false,
            .qos = .{ .history = .keep_all, .overflow = .block },
        },
    );
    defer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 1_000_000 });
    defer client.deinit();

    try std.testing.expect(server.request_topic.direct);
    try std.testing.expect(server.reply_topic.direct);

    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        var request = try client.loanRequest(1, 4);
        @memcpy(request.payload()[0..4], "ping");
        const id = try request.send();
        try std.testing.expect(try server.serveOnce(1_000_000));
        var view = try client.receiveReplyView(id, 1_000_000);
        try std.testing.expectEqual(wire.Status.ok, view.status);
        try std.testing.expectEqualStrings("ping", view.payload);
        view.release();
    }
}

test "rpc: direct topics release the request before the reply becomes visible" {
    const server = try Server.create(
        std.testing.allocator,
        test_service,
        &test_handlers,
        null,
        .{
            .block_size = 512,
            .block_count = 1,
            .ring_capacity = 8,
            .spsc = true,
            .track_stats = false,
            .qos = .{ .history = .keep_all, .overflow = .block },
        },
    );
    defer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 1_000_000 });
    defer client.deinit();

    const Context = struct {
        client: *Client,
        server: *Server,
        iterations: usize,

        fn run(ctx: *@This()) void {
            var i: usize = 0;
            while (i < ctx.iterations) : (i += 1) {
                _ = ctx.server.serveOnce(1_000_000) catch return;
            }
        }
    };

    var ctx = Context{ .client = client, .server = server, .iterations = 5000 };
    const thread = try std.Thread.spawn(.{}, Context.run, .{&ctx});
    defer thread.join();

    var i: usize = 0;
    while (i < ctx.iterations) : (i += 1) {
        var request = try client.loanRequest(1, 4);
        @memcpy(request.payload()[0..4], "ping");
        const id = try request.send();
        var view = try client.receiveReplyView(id, 1_000_000);
        try std.testing.expectEqual(wire.Status.ok, view.status);
        try std.testing.expectEqualStrings("ping", view.payload);
        view.release();
    }
}

test "rpc: fire-and-forget dispatches without a reply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    try pair.client.sendRequestFireAndForget(1, "fire");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    try std.testing.expectEqual(@as(?topic_mod.Received, null), try pair.client.reply_sub.take());
}

test "rpc: streamed reply chunks are delivered in order" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(4, "x");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));

    var first = try pair.client.receiveReplyChunk(id, 1_000_000);
    try std.testing.expect(!first.is_final);
    try std.testing.expectEqualStrings("a", first.payload);
    first.release();

    var second = try pair.client.receiveReplyChunk(id, 1_000_000);
    try std.testing.expect(!second.is_final);
    try std.testing.expectEqualStrings("b", second.payload);
    second.release();

    var last = try pair.client.receiveReplyChunk(id, 1_000_000);
    try std.testing.expect(last.is_final);
    try std.testing.expectEqualStrings("c", last.payload);
    last.release();
}

test "rpc: streamed chunks concatenate through receiveReply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(4, "x");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    var out: [8]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.ok, result.status);
    try std.testing.expectEqual(@as(usize, 3), result.written);
    try std.testing.expectEqualStrings("abc", out[0..3]);
}

test "rpc: two clients share one server and filter replies by request id" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }
    const second = try Client.initFromServer(std.testing.allocator, pair.server, .{ .timeout_ns = 1_000_000 });
    defer second.deinit();

    const first_id = try pair.client.sendRequest(1, "one");
    const second_id = try second.sendRequest(1, "two");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    try std.testing.expect(try pair.server.serveOnce(1_000_000));

    var out: [16]u8 = undefined;
    const first = try pair.client.receiveReply(first_id, &out, 1_000_000);
    try std.testing.expectEqualStrings("one", out[0..first.written]);
    const other = try second.receiveReply(second_id, &out, 1_000_000);
    try std.testing.expectEqualStrings("two", out[0..other.written]);
}

test "rpc: dynamic server open and multiple servers share a service" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-rpc-dynamic-{d}.sock", .{std.c.getpid()});

    const broker = try broker_mod.Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    const config = service_mod.Config{
        .block_size = 512,
        .block_count = 32,
        .ring_capacity = 16,
        .qos = .{ .history = .keep_all, .overflow = .block },
        .spsc = false,
        .track_stats = false,
        .spin_ns = 50_000,
    };
    {
        var first = try Server.create(std.testing.allocator, test_service, &test_handlers, null, config);
        defer first.deinit();
        try first.register(path);

        var second = try Server.open(std.testing.allocator, test_service, &test_handlers, null, config, path);
        defer second.deinit();

        var client_a = try Client.open(std.testing.allocator, test_service.name, path, .{ .timeout_ns = 1_000_000 });
        defer client_a.deinit();
        var client_b = try Client.open(std.testing.allocator, test_service.name, path, .{ .timeout_ns = 1_000_000 });
        defer client_b.deinit();

        var out: [64]u8 = undefined;

        const id_a = try client_a.sendRequest(1, "one");
        try std.testing.expect(try first.serveOnce(1_000_000));
        const result_a = try client_a.receiveReply(id_a, &out, 1_000_000);
        try std.testing.expectEqualStrings("one", out[0..result_a.written]);

        const id_b = try client_b.sendRequest(1, "two");
        try std.testing.expect(try second.serveOnce(1_000_000));
        const result_b = try client_b.receiveReply(id_b, &out, 1_000_000);
        try std.testing.expectEqualStrings("two", out[0..result_b.written]);

        // Any server can serve any client.
        const id_c = try client_a.sendRequest(1, "three");
        try std.testing.expect(try second.serveOnce(1_000_000));
        const result_c = try client_a.receiveReply(id_c, &out, 1_000_000);
        try std.testing.expectEqualStrings("three", out[0..result_c.written]);

        first.heartbeat();
    }

    const list_client = broker_mod.Client.init(path);
    const entries = try list_client.list(std.testing.allocator);
    defer {
        for (entries) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 0), entries.len);
    try list_client.shutdown();
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "rpc: filesystem registry opens a service without a broker" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-rpc-fs-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);

    const config = service_mod.Config{
        .block_size = 512,
        .block_count = 32,
        .ring_capacity = 16,
        .qos = .{ .history = .keep_all, .overflow = .block },
        .spsc = false,
        .track_stats = false,
        .spin_ns = 50_000,
    };

    {
        var first = try Server.createWithRegistry(std.testing.allocator, test_service, &test_handlers, null, config, root);
        defer first.deinit();
        var second = try Server.openWithRegistry(std.testing.allocator, test_service, &test_handlers, null, config, root);
        defer second.deinit();

        var client_a = try Client.openWithRegistry(std.testing.allocator, test_service.name, root, .{ .timeout_ns = 1_000_000 });
        defer client_a.deinit();
        var client_b = try Client.openWithRegistry(std.testing.allocator, test_service.name, root, .{ .timeout_ns = 1_000_000 });
        defer client_b.deinit();

        var out: [64]u8 = undefined;
        const id_a = try client_a.sendRequest(1, "one");
        try std.testing.expect(try first.serveOnce(1_000_000));
        const result_a = try client_a.receiveReply(id_a, &out, 1_000_000);
        try std.testing.expectEqualStrings("one", out[0..result_a.written]);

        const id_b = try client_b.sendRequest(1, "two");
        try std.testing.expect(try second.serveOnce(1_000_000));
        const result_b = try client_b.receiveReply(id_b, &out, 1_000_000);
        try std.testing.expectEqualStrings("two", out[0..result_b.written]);

        const id_c = try client_a.sendRequest(1, "three");
        try std.testing.expect(try second.serveOnce(1_000_000));
        const result_c = try client_a.receiveReply(id_c, &out, 1_000_000);
        try std.testing.expectEqualStrings("three", out[0..result_c.written]);
    }

    const registry = fs_registry.Registry.init(std.testing.allocator, root);
    try std.testing.expect((try registry.open("test/request")) == null);
}

test "rpc: a forked client opens a filesystem-registry service" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-rpc-fs-proc-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);

    const config = service_mod.Config{
        .block_size = 512,
        .block_count = 32,
        .ring_capacity = 16,
        .qos = .{ .history = .keep_all, .overflow = .block },
        .spsc = true,
        .track_stats = false,
        .spin_ns = 50_000,
    };
    var server = try Server.createWithRegistry(std.testing.allocator, test_service, &test_handlers, null, config, root);
    defer server.deinit();

    var pipe_fds: [2]posix.fd_t = undefined;
    if (std.c.pipe(&pipe_fds) != 0) return error.PipeFailed;
    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(pipe_fds[0]);
        _ = std.c.close(pipe_fds[1]);
        return error.ForkFailed;
    }
    if (pid == 0) {
        _ = std.c.close(pipe_fds[0]);
        var client = Client.openWithRegistry(std.testing.allocator, test_service.name, root, .{
            .timeout_ns = 1_000_000,
        }) catch std.c._exit(10);
        const ready = [_]u8{'r'};
        _ = std.c.write(pipe_fds[1], &ready, 1);
        var out: [16]u8 = undefined;
        const result = client.call(1, "ping", &out, 1_000_000) catch std.c._exit(11);
        if (result.status != .ok or !std.mem.eql(u8, out[0..result.written], "ping")) std.c._exit(12);
        const done = [_]u8{'d'};
        _ = std.c.write(pipe_fds[1], &done, 1);
        client.deinit();
        _ = std.c.close(pipe_fds[1]);
        std.c._exit(0);
    }

    _ = std.c.close(pipe_fds[1]);
    var byte: [1]u8 = undefined;
    if (std.c.read(pipe_fds[0], &byte, 1) != 1 or byte[0] != 'r') {
        _ = std.c.close(pipe_fds[0]);
        return error.ChildFailed;
    }
    try std.testing.expect(try server.serveOnce(1_000_000));
    if (std.c.read(pipe_fds[0], &byte, 1) != 1 or byte[0] != 'd') {
        _ = std.c.close(pipe_fds[0]);
        return error.ChildFailed;
    }
    _ = std.c.close(pipe_fds[0]);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}
