//! Exact process-local mmap accounting for the DDS local bus.
const std = @import("std");

pub const Budget = struct {
    limit: u64,
    mapped: u64 = 0,
    peak: u64 = 0,

    pub fn available(self: *const Budget) u64 {
        return self.limit - self.mapped;
    }
    pub fn charge(self: *Budget, bytes: u64) error{MemoryBudgetExceeded}!void {
        if (bytes > self.available()) return error.MemoryBudgetExceeded;
        self.mapped += bytes;
        self.peak = @max(self.peak, self.mapped);
    }
    pub fn release(self: *Budget, bytes: u64) void {
        std.debug.assert(bytes <= self.mapped);
        self.mapped -= bytes;
    }
};

test "mapping budget includes migration overlap and rejects overflow" {
    var budget: Budget = .{ .limit = 24 };
    try budget.charge(8);
    try budget.charge(16);
    try std.testing.expectError(error.MemoryBudgetExceeded, budget.charge(1));
    try std.testing.expectEqual(@as(u64, 24), budget.mapped);
    budget.release(8);
    try std.testing.expectEqual(@as(u64, 8), budget.available());
    try budget.charge(8);
    budget.release(24);
    try std.testing.expectEqual(@as(u64, 0), budget.mapped);
    try std.testing.expectEqual(@as(u64, 24), budget.peak);
    budget.limit = std.math.maxInt(u64);
    try budget.charge(std.math.maxInt(u64));
    try std.testing.expectError(error.MemoryBudgetExceeded, budget.charge(1));
}
