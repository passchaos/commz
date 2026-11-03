//! Bounded gossip exchange for local discovery metadata.
//!
//! Entries carry the same segment metadata as the broker, but never descriptors:
//! gossip is metadata propagation only. A broker or registry owner can merge
//! gossiped entries and decide how to expose them.

const std = @import("std");
const udp = @import("udp.zig");

pub const magic: u32 = 0x474F_5353; // "GOSS"
pub const version: u16 = 1;
pub const max_entries: usize = 64;
pub const max_message_bytes: usize = 4096;
pub const max_name_len: usize = 64;

pub const Entry = struct {
    name: []u8,
    segment_id: u32,
    owner_pid: u32,
    total_size: u64,
    block_size: u64,
    block_count: u64,
    ring_capacity: u64,
    generation: u64,
};

pub const Peer = struct {
    address: [4]u8,
    port: u16,
};

pub const Error = error{
    TooLarge,
    InvalidMagic,
    VersionMismatch,
    TooManyEntries,
    InvalidName,
    Truncated,
    OutOfMemory,
};

pub const Node = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Node {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Node) void {
        for (self.entries.items) |entry| self.allocator.free(entry.name);
        self.entries.deinit(self.allocator);
    }

    pub fn find(self: *const Node, name: []const u8) ?Entry {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    pub fn upsert(self: *Node, entry: Entry) !void {
        if (!validName(entry.name)) {
            self.allocator.free(entry.name);
            return error.InvalidName;
        }
        for (self.entries.items) |*existing| {
            if (std.mem.eql(u8, existing.name, entry.name)) {
                self.allocator.free(existing.name);
                existing.* = entry;
                return;
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.allocator.free(entry.name);
            return error.TooManyEntries;
        }
        try self.entries.append(self.allocator, entry);
    }

    /// Merge decoded entries, taking ownership of their names.
    pub fn mergeOwned(self: *Node, entries: []Entry) usize {
        var merged: usize = 0;
        for (entries) |entry| {
            self.upsert(entry) catch |err| switch (err) {
                error.InvalidName, error.TooManyEntries => {
                    // `upsert` frees the name on rejection.
                    continue;
                },
                error.OutOfMemory => {
                    self.allocator.free(entry.name);
                    continue;
                },
            };
            merged += 1;
        }
        return merged;
    }

    pub fn encode(self: *const Node, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, &[_]u8{
            @intCast((magic >> 24) & 0xFF),
            @intCast((magic >> 16) & 0xFF),
            @intCast((magic >> 8) & 0xFF),
            @intCast(magic & 0xFF),
            @intCast(version >> 8),
            @intCast(version & 0xFF),
            @intCast(self.entries.items.len >> 8),
            @intCast(self.entries.items.len & 0xFF),
        });
        for (self.entries.items) |entry| {
            try appendU16(&out, allocator, @intCast(entry.name.len));
            try out.appendSlice(allocator, entry.name);
            try appendU32(&out, allocator, entry.segment_id);
            try appendU32(&out, allocator, entry.owner_pid);
            try appendU64(&out, allocator, entry.total_size);
            try appendU64(&out, allocator, entry.block_size);
            try appendU64(&out, allocator, entry.block_count);
            try appendU64(&out, allocator, entry.ring_capacity);
            try appendU64(&out, allocator, entry.generation);
        }
        if (out.items.len > max_message_bytes) return error.TooLarge;
        return out.toOwnedSlice(allocator);
    }
};

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error![]Entry {
    if (bytes.len > max_message_bytes) return error.TooLarge;
    var reader = Reader{ .bytes = bytes };
    const got_magic = try reader.readU32();
    if (got_magic != magic) return error.InvalidMagic;
    const got_version = try reader.readU16();
    if (got_version != version) return error.VersionMismatch;
    const count = try reader.readU16();
    if (count > max_entries) return error.TooManyEntries;

    const entries = try allocator.alloc(Entry, count);
    var created: usize = 0;
    errdefer {
        for (entries[0..created]) |entry| allocator.free(entry.name);
        allocator.free(entries);
    }

    while (created < count) : (created += 1) {
        const name_len = try reader.readU16();
        if (name_len == 0 or name_len > max_name_len) return error.InvalidName;
        const name = try allocator.dupe(u8, try reader.readBytes(name_len));
        errdefer allocator.free(name);
        entries[created] = .{
            .name = name,
            .segment_id = try reader.readU32(),
            .owner_pid = try reader.readU32(),
            .total_size = try reader.readU64(),
            .block_size = try reader.readU64(),
            .block_count = try reader.readU64(),
            .ring_capacity = try reader.readU64(),
            .generation = try reader.readU64(),
        };
    }
    return entries;
}

pub const Service = struct {
    allocator: std.mem.Allocator,
    node: Node,
    socket: udp.UdpSocket,
    peers: std.ArrayList(Peer) = .empty,

    pub fn init(allocator: std.mem.Allocator, bind_port: u16) !Service {
        var socket = try udp.UdpSocket.open(.{ 0, 0, 0, 0 }, bind_port);
        errdefer socket.deinit();
        try socket.setReceiveTimeout(200);
        return .{
            .allocator = allocator,
            .node = Node.init(allocator),
            .socket = socket,
        };
    }

    pub fn deinit(self: *Service) void {
        self.socket.deinit();
        self.peers.deinit(self.allocator);
        self.node.deinit();
    }

    pub fn addPeer(self: *Service, peer: Peer) !void {
        for (self.peers.items) |existing| {
            if (std.mem.eql(u8, &existing.address, &peer.address) and existing.port == peer.port) return;
        }
        try self.peers.append(self.allocator, peer);
    }

    pub fn localPort(self: *const Service) !u16 {
        return self.socket.localPort();
    }

    pub fn broadcast(self: *Service) !usize {
        const bytes = try self.node.encode(self.allocator);
        defer self.allocator.free(bytes);
        var sent: usize = 0;
        for (self.peers.items) |peer| {
            self.socket.sendTo(peer.address, peer.port, bytes) catch continue;
            sent += 1;
        }
        return sent;
    }

    /// Receive and merge one gossip message. Returns the number of accepted
    /// entries, or 0 on timeout/malformed input.
    pub fn poll(self: *Service) !usize {
        var buffer: [max_message_bytes]u8 = undefined;
        const received = (try self.socket.receive(&buffer)) orelse return 0;
        const entries = decode(self.allocator, received.data) catch return 0;
        const merged = self.node.mergeOwned(entries);
        self.allocator.free(entries);
        return merged;
    }
};

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len) return false;
    for (name) |byte| {
        switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '/', ':', '@' => {},
            else => return false,
        }
    }
    return true;
}

fn appendU16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u16) !void {
    try out.append(allocator, @intCast(value >> 8));
    try out.append(allocator, @intCast(value & 0xFF));
}

fn appendU32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) !void {
    try out.append(allocator, @intCast((value >> 24) & 0xFF));
    try out.append(allocator, @intCast((value >> 16) & 0xFF));
    try out.append(allocator, @intCast((value >> 8) & 0xFF));
    try out.append(allocator, @intCast(value & 0xFF));
}

fn appendU64(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var index: usize = 8;
    while (index > 0) {
        index -= 1;
        try out.append(allocator, @intCast((value >> @intCast(index * 8)) & 0xFF));
    }
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn readU16(self: *Reader) Error!u16 {
        const data = try self.readBytes(2);
        return std.mem.readInt(u16, data[0..2], .big);
    }

    fn readU32(self: *Reader) Error!u32 {
        const data = try self.readBytes(4);
        return std.mem.readInt(u32, data[0..4], .big);
    }

    fn readU64(self: *Reader) Error!u64 {
        const data = try self.readBytes(8);
        return std.mem.readInt(u64, data[0..8], .big);
    }

    fn readBytes(self: *Reader, count: usize) Error![]const u8 {
        if (self.pos + count > self.bytes.len) return error.Truncated;
        const result = self.bytes[self.pos .. self.pos + count];
        self.pos += count;
        return result;
    }
};

test "gossip: encode/decode round trip and merge" {
    var node = Node.init(std.testing.allocator);
    defer node.deinit();
    try node.upsert(.{
        .name = try std.testing.allocator.dupe(u8, "camera/front"),
        .segment_id = 7,
        .owner_pid = 123,
        .total_size = 4096,
        .block_size = 1024,
        .block_count = 4,
        .ring_capacity = 4,
        .generation = 9,
    });

    const bytes = try node.encode(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    const decoded = try decode(std.testing.allocator, bytes);
    defer {
        for (decoded) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(decoded);
    }
    try std.testing.expectEqual(@as(usize, 1), decoded.len);
    try std.testing.expectEqualStrings("camera/front", decoded[0].name);
    try std.testing.expectEqual(@as(u32, 7), decoded[0].segment_id);

    var target = Node.init(std.testing.allocator);
    defer target.deinit();
    const copied = try std.testing.allocator.dupe(Entry, decoded);
    defer std.testing.allocator.free(copied);
    for (copied) |*entry| entry.name = try std.testing.allocator.dupe(u8, entry.name);
    try std.testing.expectEqual(@as(usize, 1), target.mergeOwned(copied));
    try std.testing.expectEqual(@as(u32, 7), target.find("camera/front").?.segment_id);
}

test "gossip: hostile messages are rejected" {
    try std.testing.expectError(error.InvalidMagic, decode(std.testing.allocator, "not gossip"));
    try std.testing.expectError(error.Truncated, decode(std.testing.allocator, &[_]u8{ 0x47, 0x4F, 0x53, 0x53, 0, 1 }));
    var too_many = [_]u8{ 0x47, 0x4F, 0x53, 0x53, 0, 1, 0xFF, 0xFF };
    try std.testing.expectError(error.TooManyEntries, decode(std.testing.allocator, &too_many));
}

test "gossip: two services converge over UDP" {
    var a = try Service.init(std.testing.allocator, 0);
    defer a.deinit();
    var b = try Service.init(std.testing.allocator, 0);
    defer b.deinit();

    try a.addPeer(.{ .address = .{ 127, 0, 0, 1 }, .port = try b.localPort() });
    try b.addPeer(.{ .address = .{ 127, 0, 0, 1 }, .port = try a.localPort() });

    try a.node.upsert(.{
        .name = try std.testing.allocator.dupe(u8, "from-a"),
        .segment_id = 1,
        .owner_pid = 10,
        .total_size = 4096,
        .block_size = 1024,
        .block_count = 4,
        .ring_capacity = 4,
        .generation = 1,
    });
    try a.node.upsert(.{
        .name = try std.testing.allocator.dupe(u8, "from-b"),
        .segment_id = 2,
        .owner_pid = 20,
        .total_size = 8192,
        .block_size = 2048,
        .block_count = 4,
        .ring_capacity = 4,
        .generation = 2,
    });

    _ = try a.broadcast();
    try std.testing.expectEqual(@as(usize, 2), try b.poll());
    try std.testing.expectEqual(@as(u32, 1), b.node.find("from-a").?.segment_id);
    try std.testing.expectEqual(@as(u32, 2), b.node.find("from-b").?.segment_id);

    _ = try b.broadcast();
    _ = try a.poll();
    try std.testing.expectEqual(@as(u32, 1), a.node.find("from-a").?.segment_id);
}
