//! MCAP recording and replay for commz topics. `mcap` owns the wire format;
//! this module owns the mapping from IPC samples to MCAP messages and back.

const std = @import("std");
const mcap = @import("mcap");
const topic_mod = @import("../shm/topic.zig");
const Received = topic_mod.Received;

pub const SchemaConfig = struct {
    name: []const u8,
    encoding: []const u8,
    data: []const u8 = &.{},
};

pub const Config = struct {
    topic: []const u8,
    message_encoding: []const u8 = "commz/raw",
    schema: ?SchemaConfig = null,
    writer_options: mcap.WriterOptions = .{},
};

pub const Error = error{
    AlreadyFinished,
    NotAChannel,
} || mcap.Error;

pub const Recorder = struct {
    allocator: std.mem.Allocator,
    writer: mcap.Writer,
    channel_id: mcap.ChannelId,
    sequence: u32 = 0,
    finished: bool = false,

    pub fn init(allocator: std.mem.Allocator, config: Config) Error!Recorder {
        if (config.topic.len == 0 or config.topic.len > 256) return error.NotAChannel;
        if (config.message_encoding.len == 0) return error.NotAChannel;

        var writer = try mcap.Writer.init(allocator, config.writer_options);
        errdefer writer.deinit();

        var schema_id: mcap.SchemaId = 0;
        if (config.schema) |schema| {
            if (schema.name.len == 0 or schema.encoding.len == 0) return error.NotAChannel;
            schema_id = 1;
            try writer.writeSchema(.{
                .id = schema_id,
                .name = schema.name,
                .encoding = schema.encoding,
                .data = schema.data,
            });
        }

        try writer.writeChannel(.{
            .id = 1,
            .schema_id = schema_id,
            .topic = config.topic,
            .message_encoding = config.message_encoding,
        });

        return .{
            .allocator = allocator,
            .writer = writer,
            .channel_id = 1,
        };
    }

    pub fn deinit(self: *Recorder) void {
        self.writer.deinit();
    }

    /// Record one taken IPC sample. The sample remains owned by the caller.
    pub fn record(self: *Recorder, sample: *const Received) Error!void {
        try self.recordSample(sample.timestamp_ns, sample.payload);
    }

    pub fn recordSample(self: *Recorder, timestamp_ns: u64, data: []const u8) Error!void {
        if (self.finished) return error.AlreadyFinished;
        try self.writer.writeMessage(.{
            .channel_id = self.channel_id,
            .sequence = self.sequence,
            .log_time = timestamp_ns,
            .publish_time = timestamp_ns,
            .data = data,
        });
        self.sequence += 1;
    }

    /// Finish the MCAP stream and return the complete byte buffer. The slice is
    /// owned by the recorder and valid until `deinit`.
    pub fn finish(self: *Recorder) Error![]const u8 {
        if (self.finished) return error.AlreadyFinished;
        try self.writer.finish();
        self.finished = true;
        return self.writer.bytes();
    }

    pub fn bytes(self: *Recorder) []const u8 {
        return self.writer.bytes();
    }

    /// Finish (if needed) and persist the MCAP stream to `path`.
    pub fn saveToFile(self: *Recorder, path: [:0]const u8) !void {
        if (!self.finished) _ = try self.finish();
        try writeFileAll(path, self.writer.bytes());
    }
};

fn writeFileAll(path: [:0]const u8, bytes: []const u8) !void {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_int, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (written <= 0) return error.WriteFailed;
        offset += @intCast(written);
    }
}

pub const Sample = struct {
    channel_id: mcap.ChannelId,
    sequence: u32,
    log_time: u64,
    publish_time: u64,
    data: []const u8,
};

/// Streaming reader over a finished MCAP buffer. Message payloads are zero-copy
/// views into the buffer.
pub const Player = struct {
    reader: mcap.SliceReader,
    arena: *std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, bytes: []const u8) !Player {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var reader = try mcap.SliceReader.initWithOptions(bytes, .{ .allocator = arena.allocator() });
        try reader.readMagic();
        return .{ .reader = reader, .arena = arena, .allocator = allocator };
    }

    pub fn deinit(self: *Player) void {
        self.arena.deinit();
        self.allocator.destroy(self.arena);
    }

    pub fn next(self: *Player) !?Sample {
        while (try self.reader.nextRecord()) |envelope| {
            switch (envelope.record) {
                .message => |message| {
                    return .{
                        .channel_id = message.channel_id,
                        .sequence = message.sequence,
                        .log_time = message.log_time,
                        .publish_time = message.publish_time,
                        .data = message.data,
                    };
                },
                else => continue,
            }
        }
        return null;
    }
};

pub const Diagnostics = struct {
    messages: usize,
    channels: usize,
    payload_bytes: usize,
    first_log_time: u64,
    last_log_time: u64,
    has_time_range: bool,
    /// Number of per-channel sequence discontinuities.
    sequence_gaps: usize,
};

/// Scan a finished MCAP buffer and summarize channels, payload volume, time
/// range and per-channel sequence continuity.
pub fn diagnose(allocator: std.mem.Allocator, bytes: []const u8) !Diagnostics {
    var player = try Player.init(allocator, bytes);
    defer player.deinit();

    var sequences = std.AutoHashMap(mcap.ChannelId, u32).init(allocator);
    defer sequences.deinit();

    var diagnostics: Diagnostics = .{
        .messages = 0,
        .channels = 0,
        .payload_bytes = 0,
        .first_log_time = 0,
        .last_log_time = 0,
        .has_time_range = false,
        .sequence_gaps = 0,
    };

    while (try player.next()) |sample| {
        diagnostics.messages += 1;
        diagnostics.payload_bytes += sample.data.len;
        if (!diagnostics.has_time_range or sample.log_time < diagnostics.first_log_time) {
            diagnostics.first_log_time = sample.log_time;
        }
        if (!diagnostics.has_time_range or sample.log_time > diagnostics.last_log_time) {
            diagnostics.last_log_time = sample.log_time;
        }
        diagnostics.has_time_range = true;

        const entry = try sequences.getOrPut(sample.channel_id);
        if (!entry.found_existing) {
            entry.value_ptr.* = sample.sequence;
            diagnostics.channels += 1;
        } else {
            const expected = entry.value_ptr.* +% 1;
            if (sample.sequence != expected) diagnostics.sequence_gaps += 1;
            entry.value_ptr.* = sample.sequence;
        }
    }
    return diagnostics;
}

/// Replay all samples into a topic publisher.
pub fn replay(player: *Player, publisher: *topic_mod.Publisher) !usize {
    var count: usize = 0;
    while (try player.next()) |sample| {
        const result = try publisher.publishSlice(sample.data);
        switch (result) {
            .published, .dropped_oldest => count += 1,
            else => return error.QueueFull,
        }
    }
    return count;
}

pub const Status = enum {
    partial,
};

pub fn status() Status {
    return .partial;
}

pub fn available() bool {
    return true;
}

test "record: round trip through MCAP and replay" {
    var topic = try topic_mod.Topic.create(std.testing.allocator, .{
        .name = "record/test",
        .block_size = 512,
        .block_count = 16,
        .ring_capacity = 8,
        .qos = .{ .overflow = .block, .history = .keep_all },
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();
    var recorder = try Recorder.init(std.testing.allocator, .{
        .topic = "record/test",
        .message_encoding = "commz/raw",
    });
    defer recorder.deinit();

    const payloads = [_][]const u8{ "alpha", "beta", "gamma" };
    for (payloads) |payload| {
        _ = try publisher.publishSlice(payload);
        var sample = (try subscriber.take()).?;
        defer sample.release();
        try recorder.record(&sample);
    }

    const bytes = try recorder.finish();
    try std.testing.expect(bytes.len > 0);

    var player = try Player.init(std.testing.allocator, bytes);
    defer player.deinit();
    var seen: usize = 0;
    while (try player.next()) |sample| {
        try std.testing.expectEqual(@as(mcap.ChannelId, 1), sample.channel_id);
        try std.testing.expectEqual(@as(u32, @intCast(seen)), sample.sequence);
        try std.testing.expectEqualStrings(payloads[seen], sample.data);
        seen += 1;
    }
    try std.testing.expectEqual(payloads.len, seen);

    var replay_topic = try topic_mod.Topic.create(std.testing.allocator, .{
        .name = "record/replay",
        .block_size = 512,
        .block_count = 16,
        .ring_capacity = 8,
        .qos = .{ .overflow = .block, .history = .keep_all },
    });
    defer replay_topic.deinit();
    var replay_publisher = replay_topic.publisher();
    var replay_subscriber = replay_topic.subscriber();
    var replay_player = try Player.init(std.testing.allocator, bytes);
    defer replay_player.deinit();
    try std.testing.expectEqual(payloads.len, try replay(&replay_player, &replay_publisher));

    var replay_index: usize = 0;
    while (try replay_subscriber.take()) |received| {
        var sample = received;
        defer sample.release();
        try std.testing.expectEqualStrings(payloads[replay_index], sample.payload);
        replay_index += 1;
    }
    try std.testing.expectEqual(payloads.len, replay_index);
}

test "record: schema registration and finished-state rejection" {
    var recorder = try Recorder.init(std.testing.allocator, .{
        .topic = "record/schema",
        .schema = .{ .name = "Payload", .encoding = "capnp", .data = "schema-text" },
    });
    defer recorder.deinit();

    try recorder.recordSample(100, "x");
    const bytes = try recorder.finish();
    try std.testing.expectError(error.AlreadyFinished, recorder.recordSample(200, "y"));

    var player = try Player.init(std.testing.allocator, bytes);
    defer player.deinit();
    const sample = (try player.next()).?;
    try std.testing.expectEqualStrings("x", sample.data);
}

test "record: saveToFile persists a parseable MCAP file" {
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrintZ(path_buffer[0..], "/tmp/commz-record-{d}.mcap", .{std.c.getpid()});
    defer _ = std.c.unlink(path.ptr);

    var recorder = try Recorder.init(std.testing.allocator, .{ .topic = "record/file" });
    defer recorder.deinit();
    try recorder.recordSample(1, "one");
    try recorder.recordSample(2, "two");
    try recorder.saveToFile(path);

    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY });
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    var file_bytes: [4096]u8 = undefined;
    const read_count = std.c.read(fd, &file_bytes, file_bytes.len);
    try std.testing.expect(read_count > 0);
    const bytes: []const u8 = file_bytes[0..@intCast(read_count)];

    var player = try Player.init(std.testing.allocator, bytes);
    defer player.deinit();
    const first = (try player.next()).?;
    try std.testing.expectEqualStrings("one", first.data);
    const second = (try player.next()).?;
    try std.testing.expectEqualStrings("two", second.data);
}

test "record: diagnostics summarize channel, bytes and time range" {
    var recorder = try Recorder.init(std.testing.allocator, .{ .topic = "record/diag" });
    defer recorder.deinit();
    try recorder.recordSample(100, "aa");
    try recorder.recordSample(200, "bbb");
    try recorder.recordSample(300, "c");
    const bytes = try recorder.finish();

    const diagnostics = try diagnose(std.testing.allocator, bytes);
    try std.testing.expectEqual(@as(usize, 3), diagnostics.messages);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.channels);
    try std.testing.expectEqual(@as(usize, 6), diagnostics.payload_bytes);
    try std.testing.expect(diagnostics.has_time_range);
    try std.testing.expectEqual(@as(u64, 100), diagnostics.first_log_time);
    try std.testing.expectEqual(@as(u64, 300), diagnostics.last_log_time);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.sequence_gaps);
}

test "record: bad magic is rejected" {
    try std.testing.expectError(mcap.Error.BadMagic, Player.init(std.testing.allocator, "not an mcap file"));
}
