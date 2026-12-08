//! Producer-side generation ownership; the bus mutex protects references.
const std = @import("std");
const ipc = @import("ipc");

pub const Lease = struct {
    topic: *ipc.shm.topic.Topic,
    references: u32 = 0,

    pub fn create(allocator: std.mem.Allocator, topic: *ipc.shm.topic.Topic) !*Lease {
        const self = try allocator.create(Lease);
        self.* = .{ .topic = topic };
        return self;
    }

    pub fn acquire(self: *Lease) bool {
        if (self.references == std.math.maxInt(u32)) return false;
        self.references += 1;
        return true;
    }

    pub fn release(self: *Lease) void {
        std.debug.assert(self.references != 0);
        self.references -= 1;
    }

    pub fn idle(self: *const Lease) bool {
        return self.references == 0 and self.topic.mapping_pins.load(.acquire) == 0 and
            self.topic.borrower_count.load(.acquire) == 0;
    }

    pub fn deinit(self: *Lease, allocator: std.mem.Allocator) void {
        std.debug.assert(self.references == 0);
        self.topic.deinit();
        allocator.destroy(self);
    }
};
