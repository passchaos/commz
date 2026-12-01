//! Local Zenoh-like adapter subset: key expressions over commz IPC topics.
//!
//! This is not the Zenoh wire protocol. It provides `KeyExpr` matching and a
//! `Session` that maps literal keys to local commz topics so applications can
//! use Zenoh-shaped put/subscribe semantics before a protocol bridge exists.

const std = @import("std");
const Participant = @import("../core/participant.zig").Participant;
const topic_mod = @import("../shm/topic.zig");
const Topic = topic_mod.Topic;

pub const max_key_len: usize = 60;

pub const Error = error{
    InvalidKeyExpr,
    KeyTooLong,
    TopicNameTooLong,
    QueueFull,
    TooManyTopics,
} || topic_mod.Error;

pub const KeyExpr = struct {
    bytes: []const u8,

    pub fn init(bytes: []const u8) !KeyExpr {
        if (bytes.len == 0 or bytes.len > 128) return error.InvalidKeyExpr;
        var iterator = std.mem.splitScalar(u8, bytes, '/');
        while (iterator.next()) |segment| {
            if (segment.len == 0) return error.InvalidKeyExpr;
            if (std.mem.eql(u8, segment, "*") or std.mem.eql(u8, segment, "**")) continue;
            if (std.mem.indexOfScalar(u8, segment, '*') != null) return error.InvalidKeyExpr;
            for (segment) |byte| {
                switch (byte) {
                    'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '@', ':' => {},
                    else => return error.InvalidKeyExpr,
                }
            }
        }
        return .{ .bytes = bytes };
    }

    pub fn isLiteral(self: KeyExpr) bool {
        var iterator = std.mem.splitScalar(u8, self.bytes, '/');
        while (iterator.next()) |segment| {
            if (std.mem.eql(u8, segment, "*") or std.mem.eql(u8, segment, "**")) return false;
        }
        return true;
    }

    pub fn matches(self: KeyExpr, key: []const u8) bool {
        return matchSegments(self.bytes, key);
    }
};

fn matchSegments(pattern: []const u8, key: []const u8) bool {
    if (pattern.len == 0) return key.len == 0;
    const pattern_end = std.mem.indexOfScalar(u8, pattern, '/') orelse pattern.len;
    const key_end = std.mem.indexOfScalar(u8, key, '/') orelse key.len;
    const pattern_segment = pattern[0..pattern_end];
    const key_segment = key[0..key_end];

    if (std.mem.eql(u8, pattern_segment, "**")) {
        if (pattern_end == pattern.len) return true;
        const rest_pattern = pattern[pattern_end + 1 ..];
        if (matchSegments(rest_pattern, key)) return true;
        if (key_segment.len == 0) return false;
        const rest_key = if (key_end < key.len) key[key_end + 1 ..] else "";
        return matchSegments(pattern, rest_key);
    }

    if (key_segment.len == 0) return false;
    if (!(std.mem.eql(u8, pattern_segment, "*") or std.mem.eql(u8, pattern_segment, key_segment))) return false;

    const rest_pattern = if (pattern_end < pattern.len) pattern[pattern_end + 1 ..] else "";
    const rest_key = if (key_end < key.len) key[key_end + 1 ..] else "";
    return matchSegments(rest_pattern, rest_key);
}

pub const Callback = *const fn (ctx: ?*anyopaque, key: []const u8, payload: []const u8) void;

const TopicEntry = struct {
    key: []u8,
    topic: *Topic,
};

const Subscription = struct {
    pattern: KeyExpr,
    pattern_bytes: []u8,
    callback: Callback,
    context: ?*anyopaque,
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    participant: Participant,
    topics: std.ArrayList(TopicEntry) = .empty,
    subscriptions: std.ArrayList(Subscription) = .empty,

    pub fn init(allocator: std.mem.Allocator) !Session {
        return .{
            .allocator = allocator,
            .participant = try Participant.init(allocator, .{ .name = "zenoh" }),
        };
    }

    pub fn deinit(self: *Session) void {
        for (self.subscriptions.items) |subscription| self.allocator.free(subscription.pattern_bytes);
        self.subscriptions.deinit(self.allocator);
        for (self.topics.items) |entry| self.allocator.free(entry.key);
        self.topics.deinit(self.allocator);
        self.participant.deinit();
    }

    pub fn put(self: *Session, key: []const u8, payload: []const u8) Error!void {
        if (key.len == 0 or key.len > max_key_len) return error.KeyTooLong;
        const expression = KeyExpr.init(key) catch return error.InvalidKeyExpr;
        if (!expression.isLiteral()) return error.InvalidKeyExpr;

        const topic = try self.findOrCreate(key);
        var publisher = topic.publisher();
        const result = try publisher.publishSlice(payload);
        return switch (result) {
            .published, .dropped_oldest => {},
            else => error.QueueFull,
        };
    }

    pub fn subscribe(self: *Session, pattern: []const u8, callback: Callback, context: ?*anyopaque) !void {
        const pattern_copy = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(pattern_copy);
        const expression = KeyExpr.init(pattern_copy) catch return error.InvalidKeyExpr;
        try self.subscriptions.append(self.allocator, .{
            .pattern = expression,
            .pattern_bytes = pattern_copy,
            .callback = callback,
            .context = context,
        });
    }

    /// Consume all queued samples and dispatch them to matching subscriptions.
    /// The callback's payload slice is only valid during the callback.
    pub fn poll(self: *Session) usize {
        var delivered: usize = 0;
        for (self.topics.items) |entry| {
            var subscriber = entry.topic.subscriber();
            while (subscriber.take() catch null) |sample| {
                var received = sample;
                for (self.subscriptions.items) |subscription| {
                    if (subscription.pattern.matches(entry.key)) {
                        subscription.callback(subscription.context, entry.key, received.payload);
                        delivered += 1;
                    }
                }
                received.release();
            }
        }
        return delivered;
    }

    fn findOrCreate(self: *Session, key: []const u8) Error!*Topic {
        for (self.topics.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.topic;
        }

        var name_buffer: [64]u8 = undefined;
        const topic_name = std.fmt.bufPrint(name_buffer[0..], "zn/{s}", .{key}) catch return error.TopicNameTooLong;

        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const topic = try self.participant.createTopic(.{
            .name = topic_name,
            .block_size = 1024,
            .block_count = 32,
            .ring_capacity = 16,
            .qos = .{ .overflow = .block, .history = .keep_all },
        });
        errdefer self.participant.destroyTopic(topic);
        try self.topics.append(self.allocator, .{ .key = key_copy, .topic = topic });
        return topic;
    }
};

pub const Status = enum {
    partial,
};

pub fn status() Status {
    return .partial;
}

pub fn available() bool {
    return true;
}

test "zenoh: key expression matching" {
    const wildcard = try KeyExpr.init("a/*/c");
    try std.testing.expect(wildcard.matches("a/b/c"));
    try std.testing.expect(!wildcard.matches("a/b/d/c"));

    const recursive = try KeyExpr.init("a/**");
    try std.testing.expect(recursive.matches("a/b/c"));
    try std.testing.expect(recursive.matches("a"));
    try std.testing.expect(!recursive.matches("b/c"));

    const literal = try KeyExpr.init("a/b");
    try std.testing.expect(literal.isLiteral());
    try std.testing.expect(literal.matches("a/b"));
    try std.testing.expect(!literal.matches("a/b/c"));
    try std.testing.expectError(error.InvalidKeyExpr, KeyExpr.init("a//b"));
}

test "zenoh: local session put/subscribe with wildcards" {
    const Collector = struct {
        buffer: [256]u8 = undefined,
        written: usize = 0,
        key: []const u8 = "",
        calls: usize = 0,

        fn record(ctx: ?*anyopaque, key: []const u8, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.key = key;
            const count = @min(payload.len, self.buffer.len);
            @memcpy(self.buffer[0..count], payload[0..count]);
            self.written = count;
        }
    };
    var collector = Collector{};
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();

    try session.subscribe("a/**", Collector.record, &collector);
    try session.put("a/b", "hello zenoh");
    try std.testing.expectEqual(@as(usize, 1), session.poll());
    try std.testing.expectEqualStrings("a/b", collector.key);
    try std.testing.expectEqualStrings("hello zenoh", collector.buffer[0..collector.written]);

    try session.put("other/key", "ignored");
    try std.testing.expectEqual(@as(usize, 0), session.poll());
}

test "zenoh: literal keys reject wildcards" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    try std.testing.expectError(error.InvalidKeyExpr, session.put("a/*", "x"));
    try std.testing.expectError(error.KeyTooLong, session.put("", "x"));
}
