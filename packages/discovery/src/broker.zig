//! Local discovery broker over the Unix-domain control plane.
//!
//! The broker stores registered segment descriptors (including the memfd) and
//! hands them to lookup clients with `SCM_RIGHTS`. This is the broker baseline
//! for local discovery; mDNS/SSDP/gossip are not implemented.
//!
//! The server uses a single-threaded poll loop: persistent client connections
//! are served concurrently, a slow or partial writer cannot stall other
//! clients, and registration lookup/unregister are O(1) through a name index.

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
/// Concurrent persistent connections handled by the poll event loop.
pub const max_clients: usize = 256;
const partial_timeout_ns: u64 = 5 * std.time.ns_per_s;
const max_requests_per_tick: usize = 32;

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

const ClientState = struct {
    connection: control.Connection,
    reader: control.Reader = .{},
    partial_since_ns: u64 = 0,
    dead: bool = false,
};

pub const Broker = struct {
    allocator: std.mem.Allocator,
    server: control.Server,
    entries: std.ArrayList(Entry) = .empty,
    /// Name -> index into `entries`. Kept in sync on append/swapRemove.
    index: std.StringHashMapUnmanaged(usize) = .empty,
    /// Cached minimum `last_seen_ns`; `maxInt` means recompute lazily.
    min_last_seen_ns: u64 = std.math.maxInt(u64),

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
        self.index.deinit(self.allocator);
        self.server.deinit();
        self.allocator.destroy(self);
    }

    pub fn count(self: *const Broker) usize {
        return self.entries.items.len;
    }

    /// Serve until a shutdown record is received. Persistent connections and
    /// concurrent clients are handled by the poll event loop.
    pub fn run(self: *Broker) !void {
        try self.runEventLoop(null);
    }

    /// Serve until shutdown, purging entries older than `ttl_ns`.
    pub fn runWithTtl(self: *Broker, ttl_ns: u64) !void {
        try self.runEventLoop(ttl_ns);
    }

    /// Single-threaded poll event loop over the listener and active clients.
    /// Each connection may carry multiple requests; partial records are
    /// buffered per connection and bounded by `partial_timeout_ns`.
    pub fn runEventLoop(self: *Broker, ttl_ns: ?u64) !void {
        var clients: std.ArrayListUnmanaged(ClientState) = .empty;
        defer {
            for (clients.items) |*client| {
                client.reader.reset();
                client.connection.close();
            }
            clients.deinit(self.allocator);
        }
        const poll_fds = try self.allocator.alloc(posix.pollfd, max_clients + 1);
        defer self.allocator.free(poll_fds);

        while (true) {
            const now = platform.monotonicNanos();
            if (ttl_ns) |ttl| self.maybePurge(ttl, now);

            // Close peers that stopped in the middle of a record.
            for (clients.items) |*client| {
                if (client.reader.bytes == 0) {
                    client.partial_since_ns = 0;
                } else if (client.partial_since_ns == 0) {
                    client.partial_since_ns = now;
                } else if (now -| client.partial_since_ns >= partial_timeout_ns) {
                    client.dead = true;
                }
            }
            self.compactClients(&clients);

            var timeout_ms: c_int = -1;
            if (ttl_ns) |ttl| {
                if (self.ttlTimeoutMs(ttl, now)) |ttl_ms| timeout_ms = ttl_ms;
            }
            for (clients.items) |client| {
                if (client.partial_since_ns == 0) continue;
                const elapsed = now -| client.partial_since_ns;
                const left = partial_timeout_ns -| elapsed;
                const left_ms = (left + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
                const clamped: c_int = @intCast(@min(left_ms, @as(u64, std.math.maxInt(c_int))));
                if (timeout_ms < 0 or clamped < timeout_ms) timeout_ms = clamped;
            }

            const can_accept = clients.items.len < max_clients;
            var poll_count: usize = 0;
            if (can_accept) {
                poll_fds[0] = .{ .fd = self.server.fd, .events = posix.POLL.IN, .revents = 0 };
                poll_count = 1;
            }
            const client_poll_base = poll_count;
            for (clients.items, 0..) |client, index| {
                poll_fds[client_poll_base + index] = .{
                    .fd = client.connection.fd,
                    .events = posix.POLL.IN,
                    .revents = 0,
                };
            }
            poll_count += clients.items.len;

            const ready = posix.poll(poll_fds[0..poll_count], timeout_ms) catch return error.PollFailed;
            if (ready == 0) continue;

            const existing_count = clients.items.len;
            var shutdown_requested = false;
            if (can_accept and poll_fds[0].revents & posix.POLL.IN != 0) {
                if (self.server.accept()) |accepted| {
                    var connection = accepted;
                    connection.setNonBlocking();
                    clients.append(self.allocator, .{ .connection = connection }) catch {
                        connection.close();
                    };
                    if (clients.items.len > existing_count) {
                        const new_client = &clients.items[clients.items.len - 1];
                        if (!self.processClientRecords(new_client)) shutdown_requested = true;
                    }
                } else |_| {}
            }

            var client_index: usize = 0;
            while (client_index < existing_count) : (client_index += 1) {
                const revents = poll_fds[client_poll_base + client_index].revents;
                if (revents == 0) continue;
                const client = &clients.items[client_index];
                if (client.dead) continue;
                if (revents & (posix.POLL.ERR | posix.POLL.NVAL) != 0 and client.reader.bytes == 0) {
                    client.dead = true;
                    continue;
                }
                if (!self.processClientRecords(client)) shutdown_requested = true;
            }
            self.compactClients(&clients);
            if (shutdown_requested) return;
        }
    }

    /// Drain complete records from one nonblocking client. Returns false after
    /// a shutdown record; transport/protocol errors mark the client dead.
    fn processClientRecords(self: *Broker, client: *ClientState) bool {
        var processed: usize = 0;
        while (processed < max_requests_per_tick) : (processed += 1) {
            const maybe_record = client.reader.tryRead(&client.connection) catch {
                client.dead = true;
                return true;
            };
            var record = maybe_record orelse {
                if (client.reader.bytes != 0 and client.partial_since_ns == 0) {
                    client.partial_since_ns = platform.monotonicNanos();
                }
                return true;
            };
            const keep_running = self.handleRecord(&client.connection, &record) catch {
                record.close();
                client.dead = true;
                return true;
            };
            record.close();
            if (!keep_running) {
                client.dead = true;
                return false;
            }
            client.partial_since_ns = 0;
        }
        return true;
    }

    fn compactClients(self: *Broker, clients: *std.ArrayListUnmanaged(ClientState)) void {
        _ = self;
        var index = clients.items.len;
        while (index > 0) {
            index -= 1;
            const client = &clients.items[index];
            if (!client.dead) continue;
            client.reader.reset();
            client.connection.close();
            _ = clients.swapRemove(index);
        }
    }

    /// Wait for a request or the next registration expiry.
    pub fn serveOnceWithTtl(self: *Broker, ttl_ns: u64) !bool {
        const now = platform.monotonicNanos();
        self.maybePurge(ttl_ns, now);
        var timeout_ms: c_int = -1;
        if (self.ttlTimeoutMs(ttl_ns, now)) |ttl_ms| timeout_ms = ttl_ms;
        var ready = [_]posix.pollfd{.{ .fd = self.server.fd, .events = posix.POLL.IN, .revents = 0 }};
        const rc = posix.poll(&ready, timeout_ms) catch return error.PollFailed;
        self.maybePurge(ttl_ns, platform.monotonicNanos());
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
        var min_remaining: u64 = std.math.maxInt(u64);
        while (index < self.entries.items.len) {
            const entry = self.entries.items[index];
            const expired = now_ns > entry.last_seen_ns and now_ns - entry.last_seen_ns > ttl_ns;
            if (!expired) {
                min_remaining = @min(min_remaining, entry.last_seen_ns);
                index += 1;
                continue;
            }
            _ = self.index.remove(entry.name);
            _ = std.c.close(entry.fd);
            self.allocator.free(entry.name);
            const last_index = self.entries.items.len - 1;
            _ = self.entries.swapRemove(index);
            if (index != last_index) {
                const moved = self.entries.items[index];
                if (self.index.getPtr(moved.name)) |slot| slot.* = index;
            }
            removed += 1;
        }
        self.min_last_seen_ns = min_remaining;
        return removed;
    }

    fn recomputeMinLastSeen(self: *Broker) void {
        var min_seen: u64 = std.math.maxInt(u64);
        for (self.entries.items) |entry| min_seen = @min(min_seen, entry.last_seen_ns);
        self.min_last_seen_ns = min_seen;
    }

    fn ensureMinLastSeen(self: *Broker) void {
        if (self.entries.items.len == 0) {
            self.min_last_seen_ns = std.math.maxInt(u64);
            return;
        }
        if (self.min_last_seen_ns == std.math.maxInt(u64)) self.recomputeMinLastSeen();
    }

    fn maybePurge(self: *Broker, ttl_ns: u64, now_ns: u64) void {
        self.ensureMinLastSeen();
        if (self.min_last_seen_ns == std.math.maxInt(u64)) return;
        const deadline = self.min_last_seen_ns +| ttl_ns;
        if (now_ns > deadline) _ = self.purgeExpired(ttl_ns, now_ns);
    }

    fn ttlTimeoutMs(self: *Broker, ttl_ns: u64, now_ns: u64) ?c_int {
        self.ensureMinLastSeen();
        if (self.min_last_seen_ns == std.math.maxInt(u64)) return null;
        const deadline = self.min_last_seen_ns +| ttl_ns;
        if (now_ns > deadline) return 0;
        const left_ns = deadline - now_ns + 1;
        const left_ms = (left_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        return @intCast(@min(left_ms, @as(u64, std.math.maxInt(c_int))));
    }

    /// Serve one connection until it closes or sends shutdown. Returns false
    /// after a shutdown record.
    pub fn serveOnce(self: *Broker) !bool {
        var connection = try self.server.accept();
        return self.serveConnection(&connection);
    }

    fn serveConnection(self: *Broker, connection: *control.Connection) !bool {
        defer connection.close();
        var reader = control.Reader{};
        defer reader.reset();
        while (true) {
            var record = reader.read(connection, control.default_timeout_ns) catch return true;
            defer record.close();
            const keep_running = self.handleRecord(connection, &record) catch return true;
            if (!keep_running) return false;
        }
    }

    fn handleRecord(self: *Broker, connection: *control.Connection, record: *control.Record) !bool {
        const message = record.message;
        const kind = std.enums.fromInt(control.Kind, message.kind) orelse {
            try self.replyStatus(connection, .reject, control.Status.invalid_request);
            return true;
        };
        switch (kind) {
            .register => return self.handleRegister(connection, message, record),
            .lookup => return self.handleLookup(connection, message),
            .list => return self.handleList(connection),
            .unregister => return self.handleUnregister(connection, message),
            .heartbeat => return self.handleHeartbeat(connection, message),
            .shutdown => {
                try self.replyStatus(connection, .accept_segment, control.Status.ok);
                return false;
            },
            else => {
                try self.replyStatus(connection, .reject, control.Status.invalid_request);
                return true;
            },
        }
    }

    fn handleRegister(self: *Broker, connection: *control.Connection, message: control.ControlMessage, record: *control.Record) !bool {
        if (record.fd_count != 1) {
            try self.replyStatus(connection, .reject, control.Status.invalid_request);
            return true;
        }
        const registered_fd = record.fds[0];
        record.fd_count = 0; // ownership moves to the broker entry

        if (self.index.contains(message.nameSlice())) {
            _ = std.c.close(registered_fd);
            try self.replyStatus(connection, .reject, control.Status.already_registered);
            return true;
        }
        if (self.entries.items.len >= max_entries) {
            _ = std.c.close(registered_fd);
            try self.replyStatus(connection, .reject, control.Status.busy);
            return true;
        }

        const qos = message.qosValue() catch {
            _ = std.c.close(registered_fd);
            try self.replyStatus(connection, .reject, control.Status.invalid_request);
            return true;
        };
        const owned_name = self.allocator.dupe(u8, message.nameSlice()) catch |err| {
            _ = std.c.close(registered_fd);
            return err;
        };
        const entry_index = self.entries.items.len;
        const last_seen = platform.monotonicNanos();
        self.entries.append(self.allocator, .{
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
            .last_seen_ns = last_seen,
        }) catch |err| {
            self.allocator.free(owned_name);
            _ = std.c.close(registered_fd);
            return err;
        };
        self.index.put(self.allocator, owned_name, entry_index) catch |err| {
            _ = self.entries.pop();
            self.allocator.free(owned_name);
            _ = std.c.close(registered_fd);
            return err;
        };
        self.min_last_seen_ns = @min(self.min_last_seen_ns, last_seen);
        try self.replyStatus(connection, .accept_segment, control.Status.ok);
        return true;
    }

    fn handleHeartbeat(self: *Broker, connection: *control.Connection, message: control.ControlMessage) !bool {
        if (message.nameSlice().len == 0) {
            try self.replyStatus(connection, .accept_segment, control.Status.ok);
            return true;
        }
        const entry_index = self.index.get(message.nameSlice()) orelse {
            try self.replyStatus(connection, .reject, control.Status.not_found);
            return true;
        };
        const entry = &self.entries.items[entry_index];
        if ((message.segment_id != 0 or message.generation != 0) and
            (entry.segment_id != message.segment_id or entry.generation != message.generation))
        {
            try self.replyStatus(connection, .reject, control.Status.not_found);
            return true;
        }
        const previous = entry.last_seen_ns;
        entry.last_seen_ns = platform.monotonicNanos();
        if (previous == self.min_last_seen_ns) self.min_last_seen_ns = std.math.maxInt(u64);
        try self.replyStatus(connection, .accept_segment, control.Status.ok);
        return true;
    }

    fn handleList(self: *Broker, connection: *control.Connection) !bool {
        const batch_size = 16;
        var batch: [batch_size]control.ControlMessage = undefined;
        var batch_count: usize = 0;
        for (self.entries.items) |entry| {
            if (batch_count == batch.len) {
                try connection.sendBatch(&batch);
                batch_count = 0;
            }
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
            batch[batch_count] = reply;
            batch_count += 1;
        }
        if (batch_count > 0) try connection.sendBatch(batch[0..batch_count]);
        var end = control.ControlMessage{};
        end.kind = @intFromEnum(control.Kind.list_reply);
        end.status = control.Status.not_found;
        try connection.send(end, null);
        return true;
    }

    fn handleLookup(self: *Broker, connection: *control.Connection, message: control.ControlMessage) !bool {
        const entry_index = self.index.get(message.nameSlice()) orelse {
            var reply = control.ControlMessage{};
            reply.kind = @intFromEnum(control.Kind.lookup_reply);
            reply.status = control.Status.not_found;
            reply.fd_count = 0;
            reply.name = message.name;
            try connection.send(reply, null);
            return true;
        };
        const entry = &self.entries.items[entry_index];
        var reply = control.ControlMessage{};
        reply.kind = @intFromEnum(control.Kind.lookup_reply);
        reply.status = control.Status.ok;
        reply.fd_count = 1;
        reply.segment_id = entry.segment_id;
        reply.total_size = entry.total_size;
        reply.block_size = entry.block_size;
        reply.block_count = entry.block_count;
        reply.ring_capacity = entry.ring_capacity;
        reply.generation = entry.generation;
        reply.setFanout(entry.max_subscribers, entry.history_depth);
        reply.setPayloadLayout(entry.user_header_bytes, entry.payload_alignment);
        reply.setQos(entry.qos);
        reply.name = message.name;
        try connection.send(reply, entry.fd);
        return true;
    }

    fn handleUnregister(self: *Broker, connection: *control.Connection, message: control.ControlMessage) !bool {
        if (self.remove(message.nameSlice(), message.segment_id, message.generation)) {
            try self.replyStatus(connection, .accept_segment, control.Status.ok);
        } else {
            try self.replyStatus(connection, .reject, control.Status.not_found);
        }
        return true;
    }

    fn replyStatus(self: *Broker, connection: *control.Connection, kind: control.Kind, status: u32) !void {
        _ = self;
        var reply = control.ControlMessage.initControl(kind);
        reply.status = status;
        try connection.send(reply, null);
    }

    fn remove(self: *Broker, name: []const u8, segment_id: u32, generation: u64) bool {
        const entry_index = self.index.get(name) orelse return false;
        const entry = self.entries.items[entry_index];
        if ((segment_id != 0 or generation != 0) and
            (entry.segment_id != segment_id or entry.generation != generation)) return false;
        _ = self.index.remove(name);
        if (entry.last_seen_ns == self.min_last_seen_ns) self.min_last_seen_ns = std.math.maxInt(u64);
        _ = std.c.close(entry.fd);
        self.allocator.free(entry.name);
        const last_index = self.entries.items.len - 1;
        _ = self.entries.swapRemove(entry_index);
        if (entry_index != last_index) {
            const moved = self.entries.items[entry_index];
            if (self.index.getPtr(moved.name)) |slot| slot.* = entry_index;
        }
        return true;
    }
};

fn mapSendError(err: anyerror) Error {
    return switch (err) {
        error.Timeout => error.Timeout,
        error.ConnectionClosed => error.ConnectionClosed,
        error.TooManyDescriptors => error.TooManyDescriptors,
        else => error.SendFailed,
    };
}

fn registerMessage(topic: *Topic) Error!control.ControlMessage {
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
    return message;
}

/// Persistent broker connection. Reuse one UDS connection across register,
/// lookup, heartbeat, list and unregister requests.
pub const Session = struct {
    connection: control.Connection,
    reader: control.Reader = .{},

    pub fn connect(path: []const u8) Error!Session {
        const connection = control.connect(path) catch return error.InvalidPath;
        return .{ .connection = connection };
    }

    pub fn deinit(self: *Session) void {
        self.reader.reset();
        self.connection.close();
    }

    fn exchange(self: *Session, message: control.ControlMessage, fd: ?posix.fd_t) Error!control.Record {
        self.connection.send(message, fd) catch |err| return mapSendError(err);
        return self.reader.read(&self.connection, control.default_timeout_ns) catch |err| switch (err) {
            error.Timeout => error.Timeout,
            error.ConnectionClosed => error.ConnectionClosed,
            else => error.InvalidReply,
        };
    }

    pub fn registerTopic(self: *Session, topic: *Topic) Error!void {
        topic.markShared();
        const message = try registerMessage(topic);
        var record = try self.exchange(message, topic.segmentFd());
        defer record.close();
        if (record.message.status == control.Status.already_registered) return error.AlreadyRegistered;
        if (record.message.status != control.Status.ok) return error.InvalidReply;
    }

    pub fn lookup(self: *Session, name: []const u8) Error!?control.Offer {
        const message = control.ControlMessage.initLookup(name) catch return error.InvalidName;
        var record = try self.exchange(message, null);
        defer record.close();
        if (record.message.status == control.Status.not_found) return null;
        if (record.message.kind != @intFromEnum(control.Kind.lookup_reply) or record.fd_count != 1) {
            return error.InvalidReply;
        }
        const fd = record.fds[0];
        record.fd_count = 0; // ownership transferred to the returned Offer
        return .{ .message = record.message, .fd = fd };
    }

    pub fn openTopic(self: *Session, allocator: std.mem.Allocator, name: []const u8, qos: qos_mod.Qos) !?*Topic {
        return self.openTopicBounded(allocator, name, qos, std.math.maxInt(u64));
    }

    /// Look up and attach a topic over this persistent session.
    pub fn openTopicBounded(self: *Session, allocator: std.mem.Allocator, name: []const u8, qos: qos_mod.Qos, max_mapping_bytes: u64) !?*Topic {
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

    pub fn unregister(self: *Session, name: []const u8) Error!bool {
        return self.unregisterIdentity(name, 0, 0);
    }

    pub fn unregisterTopic(self: *Session, topic: *const Topic) Error!bool {
        return self.unregisterIdentity(topic.name(), topic.segmentId(), topic.header.generation);
    }

    fn unregisterIdentity(self: *Session, name: []const u8, segment_id: u32, generation: u64) Error!bool {
        var message = control.ControlMessage.initControl(.unregister);
        message.segment_id = segment_id;
        message.generation = generation;
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;
        @memcpy(message.name[0..name.len], name);
        message.validate() catch return error.InvalidName;
        var record = try self.exchange(message, null);
        defer record.close();
        if (record.message.status == control.Status.not_found) return false;
        if (record.message.status != control.Status.ok) return error.InvalidReply;
        return true;
    }

    pub fn heartbeat(self: *Session, name: []const u8) Error!bool {
        return self.heartbeatIdentity(name, 0, 0);
    }

    pub fn heartbeatTopic(self: *Session, topic: *const Topic) Error!bool {
        return self.heartbeatIdentity(topic.name(), topic.segmentId(), topic.header.generation);
    }

    fn heartbeatIdentity(self: *Session, name: []const u8, segment_id: u32, generation: u64) Error!bool {
        var message = control.ControlMessage.initControl(.heartbeat);
        message.segment_id = segment_id;
        message.generation = generation;
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;
        @memcpy(message.name[0..name.len], name);
        message.validate() catch return error.InvalidName;
        var record = try self.exchange(message, null);
        defer record.close();
        if (record.message.status == control.Status.not_found) return false;
        if (record.message.status != control.Status.ok) return error.InvalidReply;
        return true;
    }

    pub fn list(self: *Session, allocator: std.mem.Allocator) ![]Client.EntryInfo {
        var out: std.ArrayList(Client.EntryInfo) = .empty;
        errdefer {
            for (out.items) |entry| allocator.free(entry.name);
            out.deinit(allocator);
        }
        self.connection.send(control.ControlMessage.initList(), null) catch |err| return mapSendError(err);
        while (true) {
            var record = self.reader.read(&self.connection, control.default_timeout_ns) catch return error.InvalidReply;
            defer record.close();
            if (record.message.status == control.Status.not_found) break;
            if (record.message.status != control.Status.ok) return error.InvalidReply;
            const name = try allocator.dupe(u8, record.message.nameSlice());
            errdefer allocator.free(name);
            try out.append(allocator, .{
                .name = name,
                .segment_id = record.message.segment_id,
                .total_size = record.message.total_size,
                .block_size = record.message.block_size,
                .block_count = record.message.block_count,
                .ring_capacity = record.message.ring_capacity,
                .generation = record.message.generation,
                .max_subscribers = record.message.max_subscribers,
                .history_depth = record.message.history_depth,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn shutdown(self: *Session) Error!void {
        const message = control.ControlMessage.initControl(.shutdown);
        var record = try self.exchange(message, null);
        defer record.close();
    }
};

pub const Client = struct {
    path: []const u8,

    pub fn init(path: []const u8) Client {
        return .{ .path = path };
    }

    pub fn openSession(self: *const Client) Error!Session {
        return Session.connect(self.path);
    }

    pub fn registerTopic(self: *const Client, topic: *Topic) Error!void {
        var session = try self.openSession();
        defer session.deinit();
        return session.registerTopic(topic);
    }

    /// Look up a registered segment. The caller owns the returned descriptor
    /// and must pass it to `Topic.attach` (or close it).
    pub fn lookup(self: *const Client, name: []const u8) Error!?control.Offer {
        var session = try self.openSession();
        defer session.deinit();
        return session.lookup(name);
    }

    /// Look up a registered topic and attach it. This is the automatic
    /// connect path: the broker returns the segment descriptor, the caller
    /// does not need an out-of-band offer. The caller owns the topic.
    pub fn openTopic(self: *const Client, allocator: std.mem.Allocator, name: []const u8, qos: qos_mod.Qos) !?*Topic {
        return self.openTopicBounded(allocator, name, qos, std.math.maxInt(u64));
    }

    pub fn openTopicBounded(self: *const Client, allocator: std.mem.Allocator, name: []const u8, qos: qos_mod.Qos, max_mapping_bytes: u64) !?*Topic {
        var session = try self.openSession();
        defer session.deinit();
        return session.openTopicBounded(allocator, name, qos, max_mapping_bytes);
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
        var session = try self.openSession();
        defer session.deinit();
        return session.list(allocator);
    }

    pub fn unregister(self: *const Client, name: []const u8) Error!bool {
        var session = try self.openSession();
        defer session.deinit();
        return session.unregister(name);
    }

    pub fn unregisterTopic(self: *const Client, topic: *const Topic) Error!bool {
        var session = try self.openSession();
        defer session.deinit();
        return session.unregisterTopic(topic);
    }

    /// Refresh a registered entry's TTL.
    pub fn heartbeat(self: *const Client, name: []const u8) Error!bool {
        var session = try self.openSession();
        defer session.deinit();
        return session.heartbeat(name);
    }

    pub fn heartbeatTopic(self: *const Client, topic: *const Topic) Error!bool {
        var session = try self.openSession();
        defer session.deinit();
        return session.heartbeatTopic(topic);
    }

    pub fn shutdown(self: *const Client) !void {
        var session = try self.openSession();
        defer session.deinit();
        return session.shutdown();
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

test "broker: persistent session reuses one connection" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-broker-session-{d}.sock", .{std.c.getpid()});

    const broker = try Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "session/topic",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    var session = try Session.connect(path);
    defer session.deinit();
    try session.registerTopic(topic);
    try std.testing.expect(try session.heartbeat("session/topic"));
    var offer = (try session.lookup("session/topic")).?;
    defer offer.close();
    try std.testing.expectEqual(topic.segmentId(), offer.message.segment_id);
    const entries = try session.list(std.testing.allocator);
    defer {
        for (entries) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expect(try session.unregister("session/topic"));
    try session.shutdown();

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "broker: a slow partial client does not block another client" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-broker-slow-{d}.sock", .{std.c.getpid()});

    const broker = try Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "slow/topic",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    // Open a raw connection and send a partial record, then leave it open.
    var slow = try control.connect(path);
    defer slow.close();
    var partial_message = control.ControlMessage.initControl(.heartbeat);
    @memcpy(partial_message.name[0..4], "slow");
    const partial_bytes = std.mem.asBytes(&partial_message);
    if (std.c.write(slow.fd, partial_bytes.ptr, 7) != 7) return error.WriteFailed;

    // A normal client must still be served promptly.
    const client = Client.init(path);
    try client.registerTopic(topic);
    try std.testing.expect(try client.heartbeat("slow/topic"));
    var offer = (try client.lookup("slow/topic")).?;
    defer offer.close();
    try std.testing.expectEqual(topic.segmentId(), offer.message.segment_id);
    try client.shutdown();

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "broker: list batches more than one reply chunk" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-broker-list-batch-{d}.sock", .{std.c.getpid()});

    const broker = try Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    const count = 18;
    var topics: [count]*Topic = undefined;
    var created: usize = 0;
    defer {
        for (topics[0..created]) |topic| topic.deinit();
    }
    var name_buffers: [count][32]u8 = undefined;
    for (0..count) |index| {
        const name = try std.fmt.bufPrint(&name_buffers[index], "batch/{d}", .{index});
        topics[created] = try Topic.create(std.testing.allocator, .{
            .name = name,
            .block_size = 128,
            .block_count = 4,
            .ring_capacity = 2,
        });
        created += 1;
    }

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    var session = try Session.connect(path);
    defer session.deinit();
    for (topics[0..created]) |topic| try session.registerTopic(topic);
    const entries = try session.list(std.testing.allocator);
    defer {
        for (entries) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(entries);
    }
    try std.testing.expectEqual(@as(usize, count), entries.len);
    try session.shutdown();

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}
