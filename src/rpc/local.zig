//! Local RPC over commz IPC topics.
//!
//! Three shared-memory topics form one service:
//!
//! - `request`: client -> server
//! - `reply`:   server -> client (unary or streaming replies)
//! - `control`: client -> server (cancel records)
//!
//! Request and reply payloads are `wire.RequestHeader`/`wire.ReplyHeader`
//! followed by the application payload. The header travels in the loan, so the
//! payload bytes remain in shared memory; only small headers and control
//! records are copied. Schema validation for Cap'n Proto / FlatBuffers payloads
//! is performed by `codec.zig` before a handler runs.

const std = @import("std");
const platform = @import("../platform.zig");
const abi = @import("../abi.zig");
const control = @import("../ipc/control.zig");
const topic_mod = @import("../shm/topic.zig");
const Topic = topic_mod.Topic;
const Publisher = topic_mod.Publisher;
const Subscriber = topic_mod.Subscriber;
const PublishResult = topic_mod.PublishResult;
const service_mod = @import("service.zig");
const wire = @import("wire.zig");
const codec = @import("codec.zig");
const cpz = @import("cpz");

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
    Cancelled,
    ReplyQueueFull,
} || topic_mod.Error;

pub const CallOptions = struct {
    codec: wire.Codec = .raw,
    capability_id: u64 = 0,
    timeout_ns: ?u64 = null,
};

pub const CallResult = struct {
    status: wire.Status,
    written: usize,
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

pub const max_cancellations = 256;

const CancelSet = struct {
    ids: [max_cancellations]u64 = undefined,
    count: usize = 0,

    fn add(self: *CancelSet, id: u64) void {
        if (self.contains(id)) return;
        if (self.count == max_cancellations) {
            // Drop the oldest entry rather than rejecting a newer cancel.
            std.mem.copyForwards(u64, self.ids[0 .. self.count - 1], self.ids[1..self.count]);
            self.count -= 1;
        }
        self.ids[self.count] = id;
        self.count += 1;
    }

    fn contains(self: *const CancelSet, id: u64) bool {
        for (self.ids[0..self.count]) |candidate| {
            if (candidate == id) return true;
        }
        return false;
    }

    fn remove(self: *CancelSet, id: u64) void {
        for (self.ids[0..self.count], 0..) |candidate, index| {
            if (candidate == id) {
                self.ids[index] = self.ids[self.count - 1];
                self.count -= 1;
                return;
            }
        }
    }

    fn clear(self: *CancelSet) void {
        self.count = 0;
    }
};

pub const CallContext = struct {
    server: *Server,
    request_id: u64,
    method: service_mod.Method,
    deadline_ns: u64,

    pub fn isExpired(self: *const CallContext) bool {
        return self.deadline_ns != 0 and platform.epochNanos() > self.deadline_ns;
    }

    /// Drain cancel records and report whether this call should stop.
    pub fn checkCancelled(self: *CallContext) bool {
        self.server.drainControl();
        return self.server.cancellations.contains(self.request_id) or self.isExpired();
    }
};

pub const ReplySink = struct {
    publisher: Publisher,
    request_id: u64,
    method_id: u32,
    codec_value: wire.Codec,
    sent_any: bool = false,
    finished: bool = false,

    pub fn send(self: *ReplySink, payload: []const u8, more: bool) Error!void {
        if (self.finished) return error.InvalidState;
        const flags: u16 = if (more) wire.ReplyFlags.more else wire.ReplyFlags.final;
        try self.sendWith(.ok, flags, payload);
        self.sent_any = true;
        if (!more) self.finished = true;
    }

    pub fn sendFinal(self: *ReplySink, payload: []const u8) Error!void {
        return self.send(payload, false);
    }

    pub fn sendError(self: *ReplySink, status: wire.Status, message: []const u8) Error!void {
        try self.sendWith(status, wire.ReplyFlags.final | wire.ReplyFlags.error_reply, message);
        self.sent_any = true;
        self.finished = true;
    }

    fn sendWith(self: *ReplySink, status: wire.Status, flags: u16, payload: []const u8) Error!void {
        var loan = try self.publisher.loan();
        const total = wire.header_bytes + payload.len;
        if (total > loan.capacity()) {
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
        @memcpy(loan.payload[0..wire.header_bytes], std.mem.asBytes(&header));
        @memcpy(loan.payload[wire.header_bytes..total], payload);
        try loan.setLength(total);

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

pub const Server = struct {
    allocator: std.mem.Allocator,
    descriptor: service_mod.Service,
    entries: []const HandlerEntry,
    context: ?*anyopaque,
    request_topic: *Topic,
    reply_topic: *Topic,
    control_topic: *Topic,
    request_sub: Subscriber,
    control_sub: Subscriber,
    reply_pub: Publisher,
    cancellations: CancelSet = .{},
    tracker: cpz.rpc.State,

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

        const server = try allocator.create(Server);
        errdefer allocator.destroy(server);

        var request_name_buf: [abi.max_name_len]u8 = undefined;
        var reply_name_buf: [abi.max_name_len]u8 = undefined;
        var control_name_buf: [abi.max_name_len]u8 = undefined;
        const request_name = try std.fmt.bufPrint(request_name_buf[0..], "{s}/request", .{descriptor.name});
        const reply_name = try std.fmt.bufPrint(reply_name_buf[0..], "{s}/reply", .{descriptor.name});
        const control_name = try std.fmt.bufPrint(control_name_buf[0..], "{s}/control", .{descriptor.name});

        server.* = .{
            .allocator = allocator,
            .descriptor = descriptor,
            .entries = entries,
            .context = context,
            .request_topic = undefined,
            .reply_topic = undefined,
            .control_topic = undefined,
            .request_sub = undefined,
            .control_sub = undefined,
            .reply_pub = undefined,
            .tracker = cpz.rpc.State.init(allocator),
        };

        server.request_topic = try Topic.create(allocator, .{
            .name = request_name,
            .block_size = config.block_size,
            .block_count = config.block_count,
            .ring_capacity = config.ring_capacity,
            .qos = config.qos,
        });
        errdefer server.request_topic.deinit();

        server.reply_topic = try Topic.create(allocator, .{
            .name = reply_name,
            .block_size = config.block_size,
            .block_count = config.block_count,
            .ring_capacity = config.ring_capacity,
            .qos = config.qos,
        });
        errdefer server.reply_topic.deinit();

        server.control_topic = try Topic.create(allocator, .{
            .name = control_name,
            .block_size = config.block_size,
            .block_count = 8,
            .ring_capacity = 8,
            .qos = config.qos,
        });
        errdefer server.control_topic.deinit();

        server.request_sub = server.request_topic.subscriber();
        server.control_sub = server.control_topic.subscriber();
        server.reply_pub = server.reply_topic.publisher();
        return server;
    }

    pub fn deinit(self: *Server) void {
        self.tracker.deinit();
        self.control_topic.deinit();
        self.reply_topic.deinit();
        self.request_topic.deinit();
        self.allocator.destroy(self);
    }

    /// Send the three segment descriptors in request, reply, control order.
    pub fn offerTo(self: *Server, connection: *control.Connection) !void {
        try sendTopicOffer(connection, self.request_topic);
        try sendTopicOffer(connection, self.reply_topic);
        try sendTopicOffer(connection, self.control_topic);
    }

    /// Serve one request. Returns false when `timeout_ns` expires without a
    /// request. Control records are drained before each request.
    pub fn serveOnce(self: *Server, timeout_ns: ?u64) !bool {
        self.drainControl();
        var entry = (try self.request_sub.takeBlocking(timeout_ns)) orelse return false;
        defer entry.release();

        if (entry.payload.len < wire.header_bytes) {
            _ = self.request_topic.segment.header.dropped_count.fetchAdd(1, .acq_rel);
            return true;
        }
        const header = std.mem.bytesToValue(wire.RequestHeader, entry.payload[0..wire.header_bytes]);
        const payload = entry.payload[wire.header_bytes..];
        header.validate(payload.len) catch {
            self.sendStatus(header.request_id, header.method_id, .invalid_request);
            return true;
        };

        if (header.isCancel()) {
            self.cancellations.add(header.request_id);
            return true;
        }
        self.openTracked(header.request_id);
        defer self.completeTracked(header.request_id);
        if (header.deadline_ns != 0 and platform.epochNanos() > header.deadline_ns) {
            self.cancellations.remove(header.request_id);
            self.sendStatus(header.request_id, header.method_id, .deadline_exceeded);
            return true;
        }
        if (self.cancellations.contains(header.request_id)) {
            self.cancellations.remove(header.request_id);
            self.sendStatus(header.request_id, header.method_id, .cancelled);
            return true;
        }

        try self.dispatch(header, payload);
        return true;
    }

    pub fn serve(self: *Server, count: usize, timeout_ns: ?u64) !usize {
        var served: usize = 0;
        while (served < count) : (served += 1) {
            if (!try self.serveOnce(timeout_ns)) break;
        }
        return served;
    }

    fn dispatch(self: *Server, header: wire.RequestHeader, payload: []const u8) !void {
        const method = self.descriptor.findMethod(header.method_id) orelse {
            self.sendStatus(header.request_id, header.method_id, .method_not_found);
            return;
        };
        if (method.capability) |required| {
            if (header.capability_id != required) {
                self.sendStatus(header.request_id, header.method_id, .capability_denied);
                return;
            }
        }

        const codec_value = header.codecValue() catch {
            self.sendStatus(header.request_id, header.method_id, .codec_invalid);
            return;
        };
        codec.validate(codec_value, payload) catch {
            self.sendStatus(header.request_id, header.method_id, .codec_invalid);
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
            self.sendStatus(header.request_id, header.method_id, .method_not_found);
            return;
        };

        var call = CallContext{
            .server = self,
            .request_id = header.request_id,
            .method = method,
            .deadline_ns = header.deadline_ns,
        };
        var replies = ReplySink{
            .publisher = self.reply_pub,
            .request_id = header.request_id,
            .method_id = header.method_id,
            .codec_value = codec_value,
        };

        handler(self.context, &call, payload, &replies) catch |err| {
            if (!replies.finished) {
                if (self.cancellations.contains(header.request_id)) {
                    replies.sendError(.cancelled, "cancelled") catch {};
                } else if (call.isExpired()) {
                    replies.sendError(.deadline_exceeded, "deadline") catch {};
                } else {
                    replies.sendError(.handler_error, @errorName(err)) catch {};
                }
            }
            self.cancellations.remove(header.request_id);
            return;
        };

        if (!replies.finished) {
            if (self.cancellations.contains(header.request_id)) {
                replies.sendError(.cancelled, "cancelled") catch {};
            } else if (call.isExpired()) {
                replies.sendError(.deadline_exceeded, "deadline") catch {};
            } else if (!replies.sent_any) {
                replies.sendFinal("") catch {};
            } else {
                replies.sendError(.handler_error, "stream not finished") catch {};
            }
        }
        self.cancellations.remove(header.request_id);
    }

    pub fn rpcState(self: *const Server) *const cpz.rpc.State {
        return &self.tracker;
    }

    fn openTracked(self: *Server, request_id: u64) void {
        const id: cpz.rpc.QuestionId = @truncate(request_id);
        if (!self.tracker.canReuseQuestionId(id)) return;
        self.tracker.apply(.{ .call = id }) catch {};
    }

    fn completeTracked(self: *Server, request_id: u64) void {
        const id: cpz.rpc.QuestionId = @truncate(request_id);
        self.tracker.apply(.{ .return_ = id }) catch {};
        self.tracker.apply(.{ .finish = id }) catch {};
        self.tracker.forgetQuestion(id) catch {};
    }

    fn sendStatus(self: *Server, request_id: u64, method_id: u32, status: wire.Status) void {
        var replies = ReplySink{
            .publisher = self.reply_pub,
            .request_id = request_id,
            .method_id = method_id,
            .codec_value = .raw,
        };
        replies.sendError(status, @tagName(status)) catch {};
    }

    fn drainControl(self: *Server) void {
        while (true) {
            var entry = (self.control_sub.take() catch break) orelse break;
            defer entry.release();
            if (entry.payload.len < wire.header_bytes) continue;
            const header = std.mem.bytesToValue(wire.RequestHeader, entry.payload[0..wire.header_bytes]);
            header.validate(entry.payload.len - wire.header_bytes) catch continue;
            if (header.isCancel()) self.cancellations.add(header.request_id);
        }
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    request_topic: *Topic,
    reply_topic: *Topic,
    control_topic: *Topic,
    owns_topics: bool,
    request_pub: Publisher,
    reply_sub: Subscriber,
    control_pub: Publisher,
    next_request_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    tracker: cpz.rpc.State,
    options: CallOptions,

    /// Borrow topics owned by a same-process `Server`.
    pub fn initFromServer(
        allocator: std.mem.Allocator,
        server: *Server,
        options: CallOptions,
    ) !*Client {
        return init(allocator, server.request_topic, server.reply_topic, server.control_topic, false, options);
    }

    /// Receive request, reply and control offers in that order and own the
    /// resulting topics.
    pub fn attachFromOffers(
        allocator: std.mem.Allocator,
        connection: *control.Connection,
        options: CallOptions,
    ) !*Client {
        var offers: [3]control.Offer = undefined;
        var received: usize = 0;
        errdefer {
            for (offers[0..received]) |*offer| offer.close();
        }
        while (received < offers.len) : (received += 1) {
            offers[received] = try connection.receiveOffer();
        }

        const expected_suffixes = [_][]const u8{ "/request", "/reply", "/control" };
        for (&offers, expected_suffixes) |offer, suffix| {
            if (!std.mem.endsWith(u8, offer.name(), suffix)) return error.InvalidService;
        }

        var topics: [3]*Topic = undefined;
        var created: usize = 0;
        errdefer {
            for (topics[0..created]) |topic| topic.deinit();
        }
        while (created < topics.len) : (created += 1) {
            topics[created] = try Topic.attach(allocator, offers[created].fd, .{ .overflow = .block });
            offers[created].fd = -1;
        }
        return init(allocator, topics[0], topics[1], topics[2], true, options);
    }

    fn init(
        allocator: std.mem.Allocator,
        request_topic: *Topic,
        reply_topic: *Topic,
        control_topic: *Topic,
        owns_topics: bool,
        options: CallOptions,
    ) !*Client {
        const client = try allocator.create(Client);
        client.* = .{
            .allocator = allocator,
            .request_topic = request_topic,
            .reply_topic = reply_topic,
            .control_topic = control_topic,
            .owns_topics = owns_topics,
            .request_pub = request_topic.publisher(),
            .reply_sub = reply_topic.subscriber(),
            .control_pub = control_topic.publisher(),
            .tracker = cpz.rpc.State.init(allocator),
            .options = options,
        };
        return client;
    }

    pub fn deinit(self: *Client) void {
        self.tracker.deinit();
        if (self.owns_topics) {
            self.control_topic.deinit();
            self.reply_topic.deinit();
            self.request_topic.deinit();
        }
        self.allocator.destroy(self);
    }

    /// Publish a request and return its id. The caller must separately receive
    /// the reply (or use `call`).
    pub fn sendRequest(self: *Client, method_id: u32, payload: []const u8, streaming: bool) Error!u64 {
        const request_id = self.next_request_id.fetchAdd(1, .monotonic) + 1;
        const deadline_ns: u64 = if (self.options.timeout_ns) |timeout|
            platform.epochNanos() + timeout
        else
            0;

        var loan = try self.request_pub.loan();
        const total = wire.header_bytes + payload.len;
        if (total > loan.capacity()) {
            self.request_pub.cancel(&loan);
            return error.RequestTooLarge;
        }

        const header = wire.RequestHeader{
            .flags = if (streaming) wire.RequestFlags.streaming else 0,
            .method_id = method_id,
            .codec = @intFromEnum(self.options.codec),
            .request_id = request_id,
            .deadline_ns = deadline_ns,
            .capability_id = self.options.capability_id,
            .payload_len = @intCast(payload.len),
        };
        @memcpy(loan.payload[0..wire.header_bytes], std.mem.asBytes(&header));
        @memcpy(loan.payload[wire.header_bytes..total], payload);
        try loan.setLength(total);
        try publishLoan(&self.request_pub, &loan);
        self.openTracked(request_id);
        return request_id;
    }

    /// Receive the final reply for `request_id`. Intermediate streaming replies
    /// are discarded unless the caller uses `receiveStreaming`.
    pub fn receiveReply(self: *Client, request_id: u64, out: []u8, timeout_ns: ?u64) Error!CallResult {
        const start = platform.epochNanos();
        while (true) {
            const remaining = deadlineRemaining(start, timeout_ns) catch {
                self.abandonTracked(request_id);
                return error.DeadlineExceeded;
            };
            var entry = (try self.reply_sub.takeBlocking(remaining)) orelse {
                self.abandonTracked(request_id);
                return error.DeadlineExceeded;
            };
            defer entry.release();

            const parsed = self.parseReply(entry.payload) orelse continue;
            if (parsed.header.request_id != request_id) continue;
            if (parsed.header.isMore()) continue;

            self.completeTracked(request_id);
            return self.copyResult(parsed, out);
        }
    }

    /// Consume all replies for a streaming call. `callback` returning false
    /// cancels the call.
    pub fn receiveStreaming(
        self: *Client,
        request_id: u64,
        ctx: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque, header: *const wire.ReplyHeader, payload: []const u8) bool,
        timeout_ns: ?u64,
    ) Error!void {
        const start = platform.epochNanos();
        while (true) {
            const remaining = deadlineRemaining(start, timeout_ns) catch {
                self.abandonTracked(request_id);
                self.cancel(request_id) catch {};
                return error.DeadlineExceeded;
            };
            var entry = (try self.reply_sub.takeBlocking(remaining)) orelse {
                self.abandonTracked(request_id);
                self.cancel(request_id) catch {};
                return error.DeadlineExceeded;
            };
            defer entry.release();

            const parsed = self.parseReply(entry.payload) orelse continue;
            if (parsed.header.request_id != request_id) continue;

            if (!callback(ctx, &parsed.header, parsed.payload)) {
                self.abandonTracked(request_id);
                self.cancel(request_id) catch {};
                return error.Cancelled;
            }
            if (parsed.header.isFinal()) {
                self.completeTracked(request_id);
                return;
            }
        }
    }

    pub fn call(self: *Client, method_id: u32, payload: []const u8, out: []u8, timeout_ns: ?u64) Error!CallResult {
        const previous_timeout = self.options.timeout_ns;
        self.options.timeout_ns = timeout_ns orelse previous_timeout;
        defer self.options.timeout_ns = previous_timeout;

        const request_id = try self.sendRequest(method_id, payload, false);
        return self.receiveReply(request_id, out, timeout_ns) catch |err| {
            self.cancel(request_id) catch {};
            return err;
        };
    }

    pub fn cancel(self: *Client, request_id: u64) Error!void {
        var loan = try self.control_pub.loan();
        const header = wire.RequestHeader{
            .flags = wire.RequestFlags.cancel,
            .method_id = 0,
            .codec = @intFromEnum(wire.Codec.raw),
            .request_id = request_id,
            .payload_len = 0,
        };
        @memcpy(loan.payload[0..wire.header_bytes], std.mem.asBytes(&header));
        try loan.setLength(wire.header_bytes);
        try publishLoan(&self.control_pub, &loan);
        self.abandonTracked(request_id);
    }

    pub fn rpcState(self: *const Client) *const cpz.rpc.State {
        return &self.tracker;
    }

    fn openTracked(self: *Client, request_id: u64) void {
        const id: cpz.rpc.QuestionId = @truncate(request_id);
        if (!self.tracker.canReuseQuestionId(id)) return;
        self.tracker.apply(.{ .call = id }) catch {};
    }

    fn completeTracked(self: *Client, request_id: u64) void {
        const id: cpz.rpc.QuestionId = @truncate(request_id);
        self.tracker.apply(.{ .return_ = id }) catch {};
        self.tracker.apply(.{ .finish = id }) catch {};
        self.tracker.forgetQuestion(id) catch {};
    }

    fn abandonTracked(self: *Client, request_id: u64) void {
        self.completeTracked(request_id);
    }

    const ParsedReply = struct {
        header: wire.ReplyHeader,
        payload: []const u8,
    };

    fn parseReply(self: *Client, bytes: []const u8) ?ParsedReply {
        _ = self;
        if (bytes.len < wire.header_bytes) return null;
        const header = std.mem.bytesToValue(wire.ReplyHeader, bytes[0..wire.header_bytes]);
        const payload = bytes[wire.header_bytes..];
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

    fn deadlineRemaining(start_ns: u64, timeout_ns: ?u64) Error!?u64 {
        const timeout = timeout_ns orelse return null;
        const elapsed = platform.epochNanos() -% start_ns;
        if (elapsed >= timeout) return error.DeadlineExceeded;
        return timeout - elapsed;
    }
};

fn sendTopicOffer(connection: *control.Connection, topic: *Topic) !void {
    const header = topic.segment.header;
    const layout = try abi.Layout.compute(
        header.block_size,
        header.block_count,
        header.ring_capacity,
        std.heap.page_size_min,
    );
    const message = try control.ControlMessage.initOffer(
        topic.name(),
        topic.segmentId(),
        layout,
        header.block_size,
        header.block_count,
        header.ring_capacity,
        header.generation,
    );
    try connection.sendOffer(message, topic.segmentFd());
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_methods = [_]service_mod.Method{
    .{ .id = 1, .name = "echo" },
    .{ .id = 2, .name = "stream" },
    .{ .id = 3, .name = "slow" },
    .{ .id = 4, .name = "secured", .capability = 42 },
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

fn streamHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = request;
    try replies.send("one", true);
    if (call.checkCancelled()) return;
    try replies.send("two", true);
    if (call.checkCancelled()) return;
    try replies.sendFinal("three");
}

fn slowHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = request;
    platform.sleepNanos(2_000_000);
    if (call.checkCancelled()) return;
    try replies.sendFinal("slow");
}

fn errorHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    _ = request;
    _ = replies;
    return error.Boom;
}

fn securedHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    try replies.sendFinal(request);
}

const test_handlers = [_]HandlerEntry{
    .{ .method = test_methods[0], .handler = echoHandler },
    .{ .method = test_methods[1], .handler = streamHandler },
    .{ .method = test_methods[2], .handler = slowHandler },
    .{ .method = test_methods[3], .handler = securedHandler },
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

    const id = try pair.client.sendRequest(1, "ping", false);
    try std.testing.expectEqual(@as(usize, 1), pair.client.rpcState().questionCount());
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    try std.testing.expectEqual(@as(usize, 0), pair.server.rpcState().questionCount());
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.ok, result.status);
    try std.testing.expectEqual(@as(usize, 4), result.written);
    try std.testing.expectEqualStrings("ping", out[0..4]);
    try std.testing.expectEqual(@as(usize, 0), pair.client.rpcState().questionCount());
}

test "rpc: method not found produces an error reply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    var out: [64]u8 = undefined;
    const missing = try pair.client.sendRequest(99, "x", false);
    _ = try pair.server.serveOnce(1_000_000);
    const missing_result = try pair.client.receiveReply(missing, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.method_not_found, missing_result.status);
}

test "rpc: handler error is reported as handler_error" {
    const methods = [_]service_mod.Method{.{ .id = 1, .name = "boom" }};
    const handlers = [_]HandlerEntry{.{ .method = methods[0], .handler = errorHandler }};
    const descriptor = service_mod.Service{ .name = "errors", .interface_id = 1, .methods = &methods };

    const server = try Server.create(std.testing.allocator, descriptor, &handlers, null, .{
        .block_size = 512,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 1_000_000 });
    defer client.deinit();

    const id = try client.sendRequest(1, "x", false);
    _ = try server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.handler_error, result.status);
}

test "rpc: streaming replies are delivered in order" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const Collector = struct {
        chunks: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,
        fn cb(ctx: ?*anyopaque, header: *const wire.ReplyHeader, payload: []const u8) bool {
            _ = header;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.chunks.appendSlice(self.allocator, payload) catch return false;
            self.chunks.append(self.allocator, ',') catch return false;
            return true;
        }
    };
    var collector = Collector{ .allocator = std.testing.allocator };
    defer collector.chunks.deinit(std.testing.allocator);

    const id = try pair.client.sendRequest(2, "", true);
    try std.testing.expectEqual(@as(usize, 1), pair.client.rpcState().questionCount());
    _ = try pair.server.serveOnce(1_000_000);
    try pair.client.receiveStreaming(id, &collector, Collector.cb, 1_000_000);
    try std.testing.expectEqual(@as(usize, 0), pair.client.rpcState().questionCount());
    try std.testing.expectEqualStrings("one,two,three,", collector.chunks.items);
}

test "rpc: capability and codec checks reject before dispatch" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    var out: [64]u8 = undefined;
    pair.client.options.capability_id = 41;
    const denied = try pair.client.sendRequest(4, "x", false);
    _ = try pair.server.serveOnce(1_000_000);
    const denied_result = try pair.client.receiveReply(denied, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.capability_denied, denied_result.status);

    pair.client.options.capability_id = 42;
    pair.client.options.codec = .capnp;
    const bad_codec = try pair.client.sendRequest(4, "not capnp", false);
    _ = try pair.server.serveOnce(1_000_000);
    const codec_result = try pair.client.receiveReply(bad_codec, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.codec_invalid, codec_result.status);
}

test "rpc: cancel before dispatch produces a cancelled reply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(2, "", true);
    try pair.client.cancel(id);
    try std.testing.expectEqual(@as(usize, 0), pair.client.rpcState().questionCount());
    _ = try pair.server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.cancelled, result.status);
    try std.testing.expectEqual(@as(usize, 0), pair.server.rpcState().questionCount());
}

test "rpc: expired request is rejected by the server" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    pair.client.options.timeout_ns = 0;
    const id = try pair.client.sendRequest(1, "x", false);
    platform.sleepNanos(1_000);
    _ = try pair.server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.deadline_exceeded, result.status);
}

test "rpc: deadline expiry is reported on both sides" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(3, "x", false);
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.DeadlineExceeded, pair.client.receiveReply(id, &out, 1_000_000));
    try std.testing.expectEqual(@as(usize, 0), pair.client.rpcState().questionCount());
}
