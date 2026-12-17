//! Local discovery broker over the Unix-domain control plane.
//!
//! The broker stores registered segment descriptors (including the memfd) and
//! hands them to lookup clients with `SCM_RIGHTS`. This is the broker baseline
//! for local discovery; mDNS/SSDP/gossip are not implemented.

const std = @import("std");
const ipc = @import("ipc");
const posix = std.posix;
const abi = ipc.abi;
const control = ipc.ipc.control;
const platform = ipc.platform;
const topic_mod = ipc.shm.topic;
const Topic = topic_mod.Topic;
const qos_mod = ipc.core.qos;

pub const max_entries: usize = 1024;

pub const Error = error{
    InvalidPath,
    AlreadyRegistered,
    NotRegistered,
    InvalidReply,
    BrokerFull,
    InvalidName,
    SendFailed,
    ShortWrite,
    Timeout,
    ConnectionClosed,
    TooManyDescriptors,
};

const Entry = struct {
    name: []u8,
    fd: posix.fd_t,
    segment_id: u32,
    total_size: u64,
    block_size: u64,
    block_count: u64,
    ring_capacity: u64,
    generation: u64,
    max_subscribers: u32,
    history_depth: u32,
    user_header_bytes: u16,
    payload_alignment: u16,
    qos: qos_mod.Qos = .{},
    last_seen_ns: u64,
};

pub const Broker = struct {
    allocator: std.mem.Allocator,
    server: control.Server,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !*Broker {
        const broker = try allocator.create(Broker);
        errdefer allocator.destroy(broker);
        broker.* = .{
            .allocator = allocator,
            .server = try control.Server.init(path),
        };
        return broker;
    }

    pub fn deinit(self: *Broker) void {
        for (self.entries.items) |entry| {
            _ = std.c.close(entry.fd);
            self.allocator.free(entry.name);
        }
        self.entries.deinit(self.allocator);
        self.server.deinit();
        self.allocator.destroy(self);
    }

    pub fn count(self: *const Broker) usize {
        return self.entries.items.len;
    }

    /// Serve until a shutdown record is received.
    pub fn run(self: *Broker) !void {
        while (try self.serveOnce()) {}
    }

    /// Serve until shutdown, purging entries older than `ttl_ns` before each
    /// request. Used by discovery liveliness tests and long-running brokers.
    pub fn runWithTtl(self: *Broker, ttl_ns: u64) !void {
        while (try self.serveOnceWithTtl(ttl_ns)) {}
    }

    /// Wait for a request or the next registration expiry.
    pub fn serveOnceWithTtl(self: *Broker, ttl_ns: u64) !bool {
        const now = platform.monotonicNanos();
        if (self.purgeExpired(ttl_ns, now) != 0) return true;
        var timeout_ms: c_int = -1;
        for (self.entries.items) |entry| {
            const age = now -| entry.last_seen_ns;
            const left = ttl_ns -| age;
            const wait_ms: c_int = @intCast(@min(left / std.time.ns_per_ms + 1, std.math.maxInt(c_int)));
            if (timeout_ms == -1 or wait_ms < timeout_ms) timeout_ms = wait_ms;
        }
        var ready = [_]posix.pollfd{.{ .fd = self.server.fd, .events = posix.POLL.IN, .revents = 0 }};
        const rc = std.c.poll(&ready, ready.len, timeout_ms);
        if (rc < 0) {
            if (posix.errno(rc) == .INTR) return true;
            return error.PollFailed;
        }
        _ = self.purgeExpired(ttl_ns, platform.monotonicNanos());
        if (rc == 0) return true;
        if (ready[0].revents & posix.POLL.IN == 0) return error.PollFailed;
        var connection = try self.server.accept();
        return self.serveConnection(&connection);
    }

    /// Remove entries whose last heartbeat/registration is older than `ttl_ns`.
    /// Their descriptors are closed. Returns the number removed.
    pub fn purgeExpired(self: *Broker, ttl_ns: u64, now_ns: u64) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = self.entries.items[index];
            const expired = now_ns > entry.last_seen_ns and now_ns - entry.last_seen_ns > ttl_ns;
            if (!expired) {
                index += 1;
                continue;
            }
            _ = std.c.close(entry.fd);
            self.allocator.free(entry.name);
            _ = self.entries.swapRemove(index);
            removed += 1;
        }
        return removed;
    }

    /// Serve one request. Returns false after a shutdown record.
    pub fn serveOnce(self: *Broker) !bool {
        var connection = try self.server.accept();
        return self.serveConnection(&connection);
    }

    fn serveConnection(self: *Broker, connection: *control.Connection) !bool {
        defer connection.close();

        const received = connection.receive() catch return true;
        const message = received.message;
        const kind = std.enums.fromInt(control.Kind, message.kind) orelse {
            if (received.fd) |fd| _ = std.c.close(fd);
            self.replyStatus(connection, .reject, control.Status.invalid_request) catch {};
            return true;
        };
        switch (kind) {
            .register => return self.handleRegister(connection, message, received.fd),
            .lookup => return self.handleLookup(connection, message),
            .list => {
                if (received.fd) |fd| _ = std.c.close(fd);
                return self.handleList(connection);
            },
            .unregister => return self.handleUnregister(connection, message),
            .heartbeat => return self.handleHeartbeat(connection, message),
            .shutdown => {
                if (received.fd) |fd| _ = std.c.close(fd);
                self.replyStatus(connection, .accept_segment, control.Status.ok) catch {};
                return false;
            },
            else => {
                if (received.fd) |fd| _ = std.c.close(fd);
                self.replyStatus(connection, .reject, control.Status.invalid_request) catch {};
                return true;
            },
        }
    }

    fn handleRegister(self: *Broker, connection: *control.Connection, message: control.ControlMessage, fd: ?posix.fd_t) !bool {
        const registered_fd = fd orelse {
            self.replyStatus(connection, .reject, control.Status.invalid_request) catch {};
            return true;
        };
        if (self.find(message.nameSlice()) != null) {
            _ = std.c.close(registered_fd);
            self.replyStatus(connection, .reject, control.Status.already_registered) catch {};
            return true;
        }
        if (self.entries.items.len >= max_entries) {
            _ = std.c.close(registered_fd);
            self.replyStatus(connection, .reject, control.Status.busy) catch {};
            return true;
        }

        const qos = message.qosValue() catch {
            _ = std.c.close(registered_fd);
            self.replyStatus(connection, .reject, control.Status.invalid_request) catch {};
            return true;
        };
        errdefer _ = std.c.close(registered_fd);
        const owned_name = try self.allocator.dupe(u8, message.nameSlice());
        errdefer self.allocator.free(owned_name);
        try self.entries.append(self.allocator, .{
            .name = owned_name,
            .fd = registered_fd,
            .segment_id = message.segment_id,
            .total_size = message.total_size,
            .block_size = message.block_size,
            .block_count = message.block_count,
            .ring_capacity = message.ring_capacity,
            .generation = message.generation,
            .max_subscribers = message.max_subscribers,
            .history_depth = message.history_depth,
            .user_header_bytes = message.user_header_bytes,
            .payload_alignment = message.payload_alignment,
            .qos = qos,
            .last_seen_ns = platform.epochNanos(),
        });
        self.replyStatus(connection, .accept_segment, control.Status.ok) catch {};
        return true;
    }

    fn handleHeartbeat(self: *Broker, connection: *control.Connection, message: control.ControlMessage) !bool {
        if (message.nameSlice().len != 0) {
            for (self.entries.items) |*entry| {
                if (!std.mem.eql(u8, entry.name, message.nameSlice())) continue;
                if ((message.segment_id != 0 or message.generation != 0) and
                    (entry.segment_id != message.segment_id or entry.generation != message.generation)) break;
                entry.last_seen_ns = platform.monotonicNanos();
                self.replyStatus(connection, .accept_segment, control.Status.ok) catch {};
                return true;
            }
            self.replyStatus(connection, .reject, control.Status.not_found) catch {};
            return true;
        }
        self.replyStatus(connection, .accept_segment, control.Status.ok) catch {};
        return true;
    }

    fn handleList(self: *Broker, connection: *control.Connection) !bool {
        for (self.entries.items) |entry| {
            var reply = control.ControlMessage{};
            reply.kind = @intFromEnum(control.Kind.list_reply);
            reply.status = control.Status.ok;
            reply.segment_id = entry.segment_id;
            reply.total_size = entry.total_size;
            reply.block_size = entry.block_size;
            reply.block_count = entry.block_count;
            reply.ring_capacity = entry.ring_capacity;
            reply.generation = entry.generation;
            reply.setFanout(entry.max_subscribers, entry.history_depth);
            reply.setQos(entry.qos);
            @memcpy(reply.name[0..entry.name.len], entry.name);
            try connection.send(reply, null);
        }
        var end = control.ControlMessage{};
        end.kind = @intFromEnum(control.Kind.list_reply);
        end.status = control.Status.not_found;
        try connection.send(end, null);
        return true;
    }

    fn handleLookup(self: *Broker, connection: *control.Connection, message: control.ControlMessage) !bool {
        const entry = self.find(message.nameSlice()) orelse {
            var reply = control.ControlMessage{};
            reply.kind = @intFromEnum(control.Kind.lookup_reply);
            reply.status = control.Status.not_found;
            reply.fd_count = 0;
            reply.name = message.name;
            connection.send(reply, null) catch {};
            return true;
        };

        const layout = abi.Layout.compute(
            entry.block_size,
            entry.block_count,
            entry.ring_capacity,
            entry.max_subscribers,
            entry.history_depth,
            entry.user_header_bytes,
            entry.payload_alignment,
            std.heap.page_size_min,
        ) catch {
            self.replyStatus(connection, .reject, control.Status.invalid_request) catch {};
            return true;
        };
        var reply = control.ControlMessage{};
        reply.kind = @intFromEnum(control.Kind.lookup_reply);
        reply.status = control.Status.ok;
        reply.fd_count = 1;
        reply.segment_id = entry.segment_id;
        reply.total_size = layout.total_size;
        reply.block_size = entry.block_size;
        reply.block_count = entry.block_count;
        reply.ring_capacity = entry.ring_capacity;
        reply.generation = entry.generation;
        reply.setFanout(entry.max_subscribers, entry.history_depth);
        reply.setPayloadLayout(entry.user_header_bytes, entry.payload_alignment);
        reply.setQos(entry.qos);
        reply.name = message.name;
        connection.send(reply, entry.fd) catch {};
        return true;
    }

    fn handleUnregister(self: *Broker, connection: *control.Connection, message: control.ControlMessage) !bool {
        if (self.remove(message.nameSlice(), message.segment_id, message.generation)) {
            self.replyStatus(connection, .accept_segment, control.Status.ok) catch {};
        } else {
            self.replyStatus(connection, .reject, control.Status.not_found) catch {};
        }
        return true;
    }

    fn replyStatus(self: *Broker, connection: *control.Connection, kind: control.Kind, status: u32) !void {
        _ = self;
        var reply = control.ControlMessage.initControl(kind);
        reply.status = status;
        try connection.send(reply, null);
    }

    fn find(self: *Broker, name: []const u8) ?Entry {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    fn remove(self: *Broker, name: []const u8, segment_id: u32, generation: u64) bool {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.name, name)) {
                if ((segment_id != 0 or generation != 0) and (entry.segment_id != segment_id or entry.generation != generation)) return false;
                _ = std.c.close(entry.fd);
                self.allocator.free(entry.name);
                _ = self.entries.swapRemove(index);
                return true;
            }
        }
        return false;
    }
};

pub const Client = struct {
    path: []const u8,

    pub fn init(path: []const u8) Client {
        return .{ .path = path };
    }

    pub fn registerTopic(self: *const Client, topic: *Topic) Error!void {
        topic.markShared();
        const header = topic.segment.header;
        const layout = abi.Layout.compute(
            header.block_size,
            header.block_count,
            header.ring_capacity,
            header.max_subscribers,
            header.history_depth,
            header.user_header_bytes,
            header.payload_alignment,
            std.heap.page_size_min,
        ) catch return error.InvalidReply;
        var message = control.ControlMessage.initRegister(
            topic.name(),
            topic.segmentId(),
            layout,
            header.block_size,
            header.block_count,
            header.ring_capacity,
            header.generation,
        ) catch return error.InvalidName;
        message.setFanout(header.max_subscribers, header.history_depth);
        message.setPayloadLayout(header.user_header_bytes, header.payload_alignment);
        message.setQos(topic.qos);
        message.validate() catch return error.InvalidReply;

        var connection = control.connect(self.path) catch return error.InvalidPath;
        defer connection.close();
        try connection.send(message, topic.segmentFd());
        const result = connection.receive() catch return error.InvalidReply;
        if (result.fd) |fd| _ = std.c.close(fd);
        if (result.message.status == control.Status.already_registered) return error.AlreadyRegistered;
        if (result.message.status != control.Status.ok) return error.InvalidReply;
    }

    /// Look up a registered segment. The caller owns the returned descriptor
    /// and must pass it to `Topic.attach` (or close it).
    pub fn lookup(self: *const Client, name: []const u8) Error!?control.Offer {
        const message = control.ControlMessage.initLookup(name) catch return error.InvalidName;
        var connection = control.connect(self.path) catch return error.InvalidPath;
        defer connection.close();
        try connection.send(message, null);

        const result = connection.receive() catch return error.InvalidReply;
        if (result.message.status == control.Status.not_found) {
            if (result.fd) |fd| _ = std.c.close(fd);
            return null;
        }
        if (result.message.kind != @intFromEnum(control.Kind.lookup_reply) or result.fd == null) {
            if (result.fd) |fd| _ = std.c.close(fd);
            return error.InvalidReply;
        }
        return .{ .message = result.message, .fd = result.fd.? };
    }

    /// Look up a registered topic and attach it. This is the automatic
    /// connect path: the broker returns the segment descriptor, the caller
    /// does not need an out-of-band offer. The caller owns the topic.
    pub fn openTopic(self: *const Client, allocator: std.mem.Allocator, name: []const u8, qos: qos_mod.Qos) !?*Topic {
        return self.openTopicBounded(allocator, name, qos, std.math.maxInt(u64));
    }

    pub fn openTopicBounded(self: *const Client, allocator: std.mem.Allocator, name: []const u8, qos: qos_mod.Qos, max_mapping_bytes: u64) !?*Topic {
        var offer = (try self.lookup(name)) orelse return null;
        defer {
            if (offer.fd >= 0) _ = std.c.close(offer.fd);
        }
        // The creator owns publisher-side policy (history, overflow,
        // durability, depth). The attaching caller may still override the
        // subscriber-side timing fields.
        var effective_qos = offer.message.qosValue() catch qos;
        effective_qos.deadline_ns = qos.deadline_ns;
        effective_qos.lifespan_ns = qos.lifespan_ns;
        effective_qos.liveliness_lease_ns = qos.liveliness_lease_ns;
        const topic = try Topic.attachBounded(allocator, offer.fd, effective_qos, max_mapping_bytes);
        offer.fd = -1;
        // The broker record is only a lookup hint. Verify that the transferred
        // descriptor still describes the registered segment before handing the
        // topic to the caller.
        if (topic.segmentId() != offer.message.segment_id or
            topic.header.generation != offer.message.generation or
            topic.header.total_size != offer.message.total_size)
        {
            topic.deinit();
            return error.InvalidReply;
        }
        return topic;
    }

    pub const OpenedSubscriber = struct {
        topic: *Topic,
        subscriber: topic_mod.Subscriber,
    };

    /// Look up, attach and subscribe in one step. Fan-out topics claim a
    /// subscriber slot and receive late-joiner history. The caller owns both
    /// the topic and the subscriber and must deinit the subscriber first.
    pub fn openSubscriber(self: *const Client, allocator: std.mem.Allocator, name: []const u8, qos: qos_mod.Qos) !?OpenedSubscriber {
        const topic = (try self.openTopic(allocator, name, qos)) orelse return null;
        errdefer topic.deinit();
        const subscriber = try topic.subscribe();
        return .{ .topic = topic, .subscriber = subscriber };
    }

    pub const EntryInfo = struct {
        name: []u8,
        segment_id: u32,
        total_size: u64,
        block_size: u64,
        block_count: u64,
        ring_capacity: u64,
        generation: u64,
        max_subscribers: u32,
        history_depth: u32,
    };

    /// List registered topics without transferring descriptors. The caller
    /// owns the returned array and each name.
    pub fn list(self: *const Client, allocator: std.mem.Allocator) ![]EntryInfo {
        var out: std.ArrayList(EntryInfo) = .empty;
        errdefer {
            for (out.items) |entry| allocator.free(entry.name);
            out.deinit(allocator);
        }
        var connection = control.connect(self.path) catch return error.InvalidPath;
        defer connection.close();
        try connection.send(control.ControlMessage.initList(), null);
        while (true) {
            const result = connection.receive() catch return error.InvalidReply;
            if (result.fd) |fd| _ = std.c.close(fd);
            if (result.message.status == control.Status.not_found) break;
            if (result.message.status != control.Status.ok) return error.InvalidReply;
            const name = try allocator.dupe(u8, result.message.nameSlice());
            errdefer allocator.free(name);
            try out.append(allocator, .{
                .name = name,
                .segment_id = result.message.segment_id,
                .total_size = result.message.total_size,
                .block_size = result.message.block_size,
                .block_count = result.message.block_count,
                .ring_capacity = result.message.ring_capacity,
                .generation = result.message.generation,
                .max_subscribers = result.message.max_subscribers,
                .history_depth = result.message.history_depth,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn unregister(self: *const Client, name: []const u8) Error!bool {
        return self.unregisterIdentity(name, 0, 0);
    }

    pub fn unregisterTopic(self: *const Client, topic: *const Topic) Error!bool {
        return self.unregisterIdentity(topic.name(), topic.segmentId(), topic.header.generation);
    }

    fn unregisterIdentity(self: *const Client, name: []const u8, segment_id: u32, generation: u64) Error!bool {
        var message = control.ControlMessage.initControl(.unregister);
        message.segment_id = segment_id;
        message.generation = generation;
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;
        @memcpy(message.name[0..name.len], name);
        message.validate() catch return error.InvalidName;

        var connection = control.connect(self.path) catch return error.InvalidPath;
        defer connection.close();
        try connection.send(message, null);
        const result = connection.receive() catch return error.InvalidReply;
        if (result.fd) |fd| _ = std.c.close(fd);
        if (result.message.status == control.Status.not_found) return false;
        if (result.message.status != control.Status.ok) return error.InvalidReply;
        return true;
    }

    /// Refresh a registered entry's TTL.
    pub fn heartbeat(self: *const Client, name: []const u8) Error!bool {
        return self.heartbeatIdentity(name, 0, 0);
    }

    pub fn heartbeatTopic(self: *const Client, topic: *const Topic) Error!bool {
        return self.heartbeatIdentity(topic.name(), topic.segmentId(), topic.header.generation);
    }

    fn heartbeatIdentity(self: *const Client, name: []const u8, segment_id: u32, generation: u64) Error!bool {
        var message = control.ControlMessage.initControl(.heartbeat);
        message.segment_id = segment_id;
        message.generation = generation;
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;
        @memcpy(message.name[0..name.len], name);
        message.validate() catch return error.InvalidName;

        var connection = control.connect(self.path) catch return error.InvalidPath;
        defer connection.close();
        try connection.send(message, null);
        const result = connection.receive() catch return error.InvalidReply;
        if (result.fd) |fd| _ = std.c.close(fd);
        if (result.message.status == control.Status.not_found) return false;
        if (result.message.status != control.Status.ok) return error.InvalidReply;
        return true;
    }

    pub fn shutdown(self: *const Client) !void {
        const message = control.ControlMessage.initControl(.shutdown);
        var connection = try control.connect(self.path);
        defer connection.close();
        try connection.send(message, null);
        const result = try connection.receive();
        if (result.fd) |fd| _ = std.c.close(fd);
    }
};

test "broker: register, lookup and unregister a topic" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-broker-{d}.sock", .{std.c.getpid()});

    const broker = try Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    const client = Client.init(path);

    var topic = try Topic.create(std.testing.allocator, .{
        .name = "broker/topic",
        .block_size = 512,
        .block_count = 16,
        .ring_capacity = 8,
        .qos = .{ .history = .keep_all, .overflow = .block, .depth = 8 },
    });
    defer topic.deinit();

    // Use a forked broker so the client can block on replies.
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        // Child owns the broker state; serve register, lookup and shutdown.
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    try client.registerTopic(topic);
    var offer = (try client.lookup("broker/topic")).?;
    defer offer.close();
    // The broker record must carry the creator's publisher policy so an
    // attached publisher does not fall back to keep_last/drop_oldest.
    const registered_qos = try offer.message.qosValue();
    try std.testing.expectEqual(qos_mod.History.keep_all, registered_qos.history);
    try std.testing.expectEqual(qos_mod.OverflowPolicy.block, registered_qos.overflow);
    try std.testing.expectEqual(@as(u32, 8), registered_qos.depth);
    try std.testing.expectEqual(topic.segmentId(), offer.message.segment_id);

    var attached = try Topic.attach(std.testing.allocator, offer.fd, .{});
    offer.fd = -1;
    defer attached.deinit();
    var publisher = attached.publisher();
    var subscriber = attached.subscriber();
    _ = try publisher.publishSlice("via-broker");
    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings("via-broker", received.payload);

    try std.testing.expect(try client.unregister("broker/topic"));
    try std.testing.expect((try client.lookup("broker/topic")) == null);
    try client.shutdown();

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "broker: heartbeat refreshes TTL and expired entries are purged" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-broker-ttl-{d}.sock", .{std.c.getpid()});

    const broker = try Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    const client = Client.init(path);

    var topic = try Topic.create(std.testing.allocator, .{
        .name = "ttl/topic",
        .block_size = 512,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer topic.deinit();

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.runWithTtl(5_000_000) catch std.c._exit(1);
        std.c._exit(0);
    }

    try client.registerTopic(topic);
    try std.testing.expect(try client.heartbeat("ttl/topic"));
    try std.testing.expect(!try client.heartbeat("missing/topic"));
    platform.sleepNanos(10_000_000);
    try std.testing.expect((try client.lookup("ttl/topic")) == null);
    try client.shutdown();

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "broker: openSubscriber auto-connects fan-out topics with history" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-broker-fanout-{d}.sock", .{std.c.getpid()});

    const broker = try Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    const client = Client.init(path);

    var topic = try Topic.create(std.testing.allocator, .{
        .name = "broker/fanout",
        .block_size = 128,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 3,
        .history_depth = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    try client.registerTopic(topic);
    var publisher = topic.publisher();
    var value: u8 = 0;
    while (value < 2) : (value += 1) {
        var loan = try publisher.loan();
        loan.payload[0] = value;
        try loan.setLength(1);
        try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publish(&loan));
    }

    var first = (try client.openSubscriber(std.testing.allocator, "broker/fanout", .{})).?;
    defer {
        first.subscriber.deinit();
        first.topic.deinit();
    }
    value = 0;
    while (value < 2) : (value += 1) {
        var received = (try first.subscriber.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }

    // Publish a live sample, then open a second subscriber. The late joiner
    // must receive the last two history samples (1 and 2).
    var loan = try publisher.loan();
    loan.payload[0] = 2;
    try loan.setLength(1);
    try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publish(&loan));

    var second = (try client.openSubscriber(std.testing.allocator, "broker/fanout", .{})).?;
    defer {
        second.subscriber.deinit();
        second.topic.deinit();
    }
    value = 1;
    while (value < 3) : (value += 1) {
        var received = (try second.subscriber.take()) orelse return error.MissingSample;
        try std.testing.expectEqual(value, received.payload[0]);
        received.release();
    }
    var live = (try first.subscriber.take()) orelse return error.MissingSample;
    try std.testing.expectEqual(@as(u8, 2), live.payload[0]);
    live.release();

    try std.testing.expect(try client.unregister("broker/fanout"));
    try client.shutdown();
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "broker: list returns registered topic metadata" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-broker-list-{d}.sock", .{std.c.getpid()});

    const broker = try Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    const client = Client.init(path);

    var first = try Topic.create(std.testing.allocator, .{
        .name = "list/first",
        .block_size = 512,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer first.deinit();
    var second = try Topic.create(std.testing.allocator, .{
        .name = "list/second",
        .block_size = 1024,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .max_subscribers = 3,
        .history_depth = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer second.deinit();

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    try client.registerTopic(first);
    try client.registerTopic(second);
    const entries = try client.list(std.testing.allocator);
    defer {
        for (entries) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    var found_second = false;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, "list/second")) {
            found_second = true;
            try std.testing.expectEqual(@as(u64, 1024), entry.block_size);
            try std.testing.expectEqual(@as(u64, 16), entry.block_count);
            try std.testing.expectEqual(@as(u32, 3), entry.max_subscribers);
            try std.testing.expectEqual(@as(u32, 2), entry.history_depth);
        }
    }
    try std.testing.expect(found_second);

    _ = try client.unregister("list/first");
    _ = try client.unregister("list/second");
    try client.shutdown();
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "broker: an idle listener closes expired registration descriptors" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/tmp/commz-broker-idle-{d}.sock", .{platform.pid()});
    const broker = try Broker.init(std.testing.allocator, path);
    defer broker.deinit();
    const topic = try Topic.create(std.testing.allocator, .{
        .name = "idle",
        .block_size = 128,
        .block_count = 2,
        .ring_capacity = 2,
    });
    defer topic.deinit();

    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        Client.init(path).registerTopic(topic) catch std.c._exit(1);
        std.c._exit(0);
    }
    try std.testing.expect(try broker.serveOnce());
    var status: c_int = 0;
    if (std.c.waitpid(child, &status, 0) != child) return error.ChildFailed;
    try std.testing.expectEqual(@as(c_int, 0), status);
    const registered_fd = broker.entries.items[0].fd;
    try std.testing.expect(try broker.serveOnceWithTtl(2 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(usize, 0), broker.count());
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(registered_fd, std.c.F.GETFD));
}
