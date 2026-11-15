//! Local participant registry. This is the in-process discovery baseline;
//! mDNS/SSDP/broker discovery layers are not implemented in the IPC milestone.

const std = @import("std");
const types = @import("../core/types.zig");
const qos_mod = @import("../core/qos.zig");

pub const max_entries: usize = 1024;

pub const Entry = struct {
    name: []const u8,
    segment_id: types.SegmentId,
    owner_pid: u32,
    total_size: u64,
    block_size: u64,
    block_count: u64,
    ring_capacity: u64,
    generation: u64 = 0,
    max_subscribers: u32 = 1,
    history_depth: u32 = 0,
    qos: qos_mod.Qos,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    lock_word: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.name);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn register(self: *Registry, entry: Entry) !void {
        if (!types.validName(entry.name, types.Limits.max_topic_name_len)) return error.InvalidName;
        self.lock();
        defer self.unlock();

        if (self.lookupLocked(entry.name)) |_| return error.AlreadyRegistered;
        if (self.entries.items.len >= max_entries) return error.RegistryFull;

        const owned_name = try self.allocator.dupe(u8, entry.name);
        errdefer self.allocator.free(owned_name);
        var copy = entry;
        copy.name = owned_name;
        try self.entries.append(self.allocator, copy);
    }

    pub fn unregister(self: *Registry, name: []const u8) bool {
        self.lock();
        defer self.unlock();

        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.name, name)) {
                self.allocator.free(entry.name);
                _ = self.entries.swapRemove(index);
                return true;
            }
        }
        return false;
    }

    pub fn lookup(self: *Registry, name: []const u8) ?Entry {
        self.lock();
        defer self.unlock();
        return self.lookupLocked(name);
    }

    pub fn count(self: *Registry) usize {
        self.lock();
        defer self.unlock();
        return self.entries.items.len;
    }

    fn lookupLocked(self: *Registry, name: []const u8) ?Entry {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    fn lock(self: *Registry) void {
        var spin: usize = 0;
        while (self.lock_word.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            spin += 1;
            if (spin & 0x3ff == 0) {
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
        }
    }

    fn unlock(self: *Registry) void {
        self.lock_word.store(0, .release);
    }
};

test "registry: register/lookup/unregister" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();

    const entry = Entry{
        .name = "camera/front",
        .segment_id = 42,
        .owner_pid = 123,
        .total_size = 4096,
        .block_size = 1024,
        .block_count = 4,
        .ring_capacity = 4,
        .qos = .{},
    };
    try registry.register(entry);
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expectEqual(@as(u32, 42), registry.lookup("camera/front").?.segment_id);
    try std.testing.expectError(error.AlreadyRegistered, registry.register(entry));
    try std.testing.expect(registry.unregister("camera/front"));
    try std.testing.expectEqual(@as(usize, 0), registry.count());
}

test "registry: invalid names and duplicate names are rejected" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();

    var bad = Entry{
        .name = "bad name",
        .segment_id = 1,
        .owner_pid = 1,
        .total_size = 4096,
        .block_size = 1024,
        .block_count = 4,
        .ring_capacity = 4,
        .qos = .{},
    };
    try std.testing.expectError(error.InvalidName, registry.register(bad));
    bad.name = "ok";
    try registry.register(bad);
    bad.name = "ok";
    try std.testing.expectError(error.AlreadyRegistered, registry.register(bad));
}
