//! Prepare a generation replacement before changing live subscriptions.
const std = @import("std");
const ipc = @import("ipc");
const Lease = @import("generation_lease.zig").Lease;

pub const Prepared = struct {
    allocator: std.mem.Allocator,
    topic: *ipc.shm.topic.Topic,
    lease: *Lease,
    name: []u8,
    subscribers: std.ArrayListUnmanaged(ipc.shm.topic.Subscriber) = .empty,
    committed: bool = false,
    restore_readers: bool,

    /// Caller owns topic and its budget charge until preparation succeeds.
    pub fn init(allocator: std.mem.Allocator, entry: anytype, topic: *ipc.shm.topic.Topic, name: []const u8, restore_readers: bool) !Prepared {
        const lease = try Lease.create(allocator, topic);
        errdefer allocator.destroy(lease);
        const copy = try allocator.dupe(u8, name);
        errdefer allocator.free(copy);
        var subscribers: std.ArrayListUnmanaged(ipc.shm.topic.Subscriber) = .empty;
        errdefer {
            for (subscribers.items) |*sub| sub.deinit();
            subscribers.deinit(allocator);
        }
        const count = if (restore_readers) entry.readers.items.len else entry.reader_slots.items.len;
        try entry.reader_slots.ensureTotalCapacity(allocator, count);
        try subscribers.ensureTotalCapacity(allocator, count);
        for (0..count) |_| subscribers.appendAssumeCapacity(try topic.subscribe());
        try entry.retired_topics.ensureUnusedCapacity(allocator, 1);
        return .{ .allocator = allocator, .topic = topic, .lease = lease, .name = copy, .subscribers = subscribers, .restore_readers = restore_readers };
    }

    pub fn commit(self: *Prepared, entry: anytype, generation: u32) void {
        if (self.restore_readers) {
            for (entry.reader_slots.items) |*slot| {
                slot.subscriber.deinit();
                slot.reader.bus_slot_entry = null;
            }
            entry.reader_slots.clearRetainingCapacity();
            for (entry.readers.items, self.subscribers.items, 0..) |reader, sub, index| {
                entry.reader_slots.appendAssumeCapacity(.{ .reader = reader, .subscriber = sub });
                reader.bus_slot_entry = entry;
                reader.bus_slot_index = @intCast(index);
                reader.requestIpcAnnouncement();
            }
        } else {
            for (entry.reader_slots.items, self.subscribers.items, 0..) |*slot, sub, index| {
                slot.subscriber.deinit();
                slot.subscriber = sub;
                slot.reader.bus_slot_index = @intCast(index);
                slot.reader.requestIpcAnnouncement();
            }
        }
        self.subscribers.clearRetainingCapacity();
        entry.retired_topics.appendAssumeCapacity(entry.lease);
        entry.topic = self.topic;
        entry.lease = self.lease;
        entry.ipc_name = self.name;
        entry.generation = generation;
        self.committed = true;
    }

    pub fn deinit(self: *Prepared) void {
        if (!self.committed) {
            for (self.subscribers.items) |*sub| sub.deinit();
            self.allocator.free(self.name);
            self.allocator.destroy(self.lease);
        }
        self.subscribers.deinit(self.allocator);
    }
};
