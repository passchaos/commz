//! Small synchronization primitives shared by the transport and DDS layers.

const std = @import("std");

/// Ticket spin lock. Used where critical sections are short and the caller
/// must not depend on an `Io` instance (Zig 0.16 removed `std.Thread.Mutex`).
pub const SpinLock = struct {
    next: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    serving: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn lock(self: *SpinLock) void {
        const ticket = self.next.fetchAdd(1, .monotonic);
        var spins: u32 = 0;
        while (self.serving.load(.acquire) != ticket) {
            spins += 1;
            if (spins < 64) {
                std.atomic.spinLoopHint();
            } else {
                _ = std.os.linux.sched_yield();
            }
        }
    }

    pub fn unlock(self: *SpinLock) void {
        _ = self.serving.fetchAdd(1, .release);
    }
};

test "spin lock serializes increments" {
    var lock: SpinLock = .{};
    var counter: u32 = 0;
    const Worker = struct {
        fn run(l: *SpinLock, c: *u32) void {
            var i: usize = 0;
            while (i < 1000) : (i += 1) {
                l.lock();
                c.* += 1;
                l.unlock();
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &lock, &counter });
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 4000), counter);
}
