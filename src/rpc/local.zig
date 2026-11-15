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
const qos_mod = @import("../core/qos.zig");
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

fn rpcTopicConfig(config: service_mod.Config, max_subscribers: u32) topic_mod.CreateConfig {
    return .{
        .block_size = config.block_size,
        .block_count = config.block_count,
        .ring_capacity = config.ring_capacity,
        .qos = config.qos,
        .spsc = config.spsc,
        .track_stats = config.track_stats,
        .max_subscribers = max_subscribers,
        // A slow client must not block replies for the other clients.
        .subscriber_overflow = .drop_newest,
    };
}

fn validateConfig(config: service_mod.Config) !void {
    try config.qos.validate();
    if (config.max_clients == 0 or config.max_clients > abi.max_fanout_subscribers) {
        return error.InvalidService;
    }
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
        try validateConfig(config);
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

        var request_config = rpcTopicConfig(config, 1);
        request_config.name = request_name;
        server.request_topic = try Topic.create(allocator, request_config);
        errdefer server.request_topic.deinit();

        var reply_config = rpcTopicConfig(config, config.max_clients);
        reply_config.name = reply_name;
        server.reply_topic = try Topic.create(allocator, reply_config);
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
        try validateConfig(config);
        try validateHandlers(descriptor, entries);

        var request_name_buf: [abi.max_name_len]u8 = undefined;
        var reply_name_buf: [abi.max_name_len]u8 = undefined;
        const request_name = try std.fmt.bufPrint(request_name_buf[0..], "{s}/request", .{descriptor.name});
        const reply_name = try std.fmt.bufPrint(reply_name_buf[0..], "{s}/reply", .{descriptor.name});

        const registry = fs_registry.Registry.init(allocator, registry_dir);
        const request = try registry.createOrOpen(request_name, rpcTopicConfig(config, 1));
        errdefer request.topic.deinit();
        const reply = try registry.createOrOpen(reply_name, rpcTopicConfig(config, config.max_clients));
        errdefer reply.topic.deinit();

        if (request.created != reply.created) {
            if (request.created) _ = registry.remove(request_name);
            if (reply.created) _ = registry.remove(reply_name);
            return error.IncompatibleService;
        }
        if (!request.created and request.topic.header.flags & abi.Flags.spsc != 0) {
            // The errdefers above own both topics; let them release exactly
            // once instead of deinitializing here as well.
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
        try validateConfig(config);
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
            // The errdefers above own both topics; let them release exactly
            // once instead of deinitializing here as well.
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
        try validateConfig(config);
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

        const request_topic = Topic.attach(allocator, request_offer.fd, attachQos(request_offer.message)) catch |err| {
            reply_offer.close();
            return err;
        };
        request_offer.fd = -1;
        const reply_topic = Topic.attach(allocator, reply_offer.fd, attachQos(reply_offer.message)) catch |err| {
            request_topic.deinit();
            return err;
        };
        reply_offer.fd = -1;
        errdefer {
            reply_topic.deinit();
            request_topic.deinit();
        }

        if (request_topic.header.flags & abi.Flags.spsc != 0) {
            // The errdefer above owns both topics.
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
            const offer_qos = offers[created].message.qosValue() catch
                qos_mod.Qos{ .overflow = .block };
            topics[created] = try Topic.attach(allocator, offers[created].fd, offer_qos);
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

        const request_topic = Topic.attach(allocator, request_offer.fd, attachQos(request_offer.message)) catch |err| {
            reply_offer.close();
            return err;
        };
        request_offer.fd = -1;
        const reply_topic = Topic.attach(allocator, reply_offer.fd, attachQos(reply_offer.message)) catch |err| {
            request_topic.deinit();
            return err;
        };
        reply_offer.fd = -1;
        errdefer {
            reply_topic.deinit();
            request_topic.deinit();
        }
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
        errdefer allocator.destroy(client);
        // A fan-out reply topic gives every client its own ring, so replies
        // are broadcast and filtered by request id instead of being stolen by
        // whichever client happens to call receive first.
        var reply_sub = if (reply_topic.fanout)
            try reply_topic.subscribe()
        else
            reply_topic.subscriber();
        errdefer if (reply_sub.fanout) reply_sub.deinit();

        client.* = .{
            .allocator = allocator,
            .request_topic = request_topic,
            .reply_topic = reply_topic,
            .owns_topics = owns_topics,
            .request_pub = request_topic.publisher(),
            .reply_sub = reply_sub,
            // Multiple clients share one reply topic. Seed the high 32 bits
            // so request ids do not collide across clients.
            .next_request_id = @as(u64, platform.randomU32()) << 32,
            .options = options,
        };
        return client;
    }

    pub fn deinit(self: *Client) void {
        if (self.reply_sub.fanout) self.reply_sub.deinit();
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

fn attachQos(message: control.ControlMessage) qos_mod.Qos {
    return message.qosValue() catch qos_mod.Qos{ .overflow = .block };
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
    message.setQos(topic.qos);
    try connection.sendOffer(message, topic.segmentFd());
}
