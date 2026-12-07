//! Atomic reference ownership for crash-recoverable subscriber references.
//! Each subscriber owns one canonical bit; process-local loan views share
//! that reference. The upper half counts publisher/queue/history references.
const std = @import("std");

pub const max_owners: u32 = 16;
const producer_unit: u32 = 1 << 16;
const owner_mask: u32 = producer_unit - 1;
const max_producers: u32 = std.math.maxInt(u16);

pub const Error = error{ InvalidOwner, NoReference, TooManyReferences };

pub const References = struct {
    value: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Only an exclusively loaned block may initialize its ownership word.
    pub fn initLoan(self: *References) void {
        self.value.store(producer_unit, .release);
    }

    fn ownerBit(index: u32) Error!u32 {
        if (index >= max_owners) return error.InvalidOwner;
        return @as(u32, 1) << @as(u5, @intCast(index));
    }

    pub fn retainProducer(self: *References, amount: u32) Error!void {
        if (amount == 0) return;
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous == 0) return error.NoReference;
            if (amount > max_producers - (previous >> 16)) return error.TooManyReferences;
            const next = previous + amount * producer_unit;
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return;
        }
    }

    /// Returns whether the last canonical reference was released.
    pub fn releaseProducer(self: *References) Error!bool {
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous >> 16 == 0) return error.NoReference;
            const next = previous - producer_unit;
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return next == 0;
        }
    }

    /// Returns true when this creates a subscriber's canonical reference.
    pub fn retainOwner(self: *References, index: u32) Error!bool {
        const bit = try ownerBit(index);
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous == 0) return error.NoReference;
            if (previous & bit != 0) return false;
            if (self.value.cmpxchgWeak(previous, previous | bit, .acq_rel, .acquire)) |actual| previous = actual else return true;
        }
    }

    /// A work-queue pop transfers its queue reference in a single CAS. A
    /// crash between pop and application delivery still leaves the owner bit.
    pub fn transferToOwner(self: *References, index: u32) Error!void {
        const bit = try ownerBit(index);
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous >> 16 == 0) return error.NoReference;
            const next = (previous - producer_unit) | bit;
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return;
        }
    }

    /// The caller validates the slot generation before release. Process
    /// death releases exactly this owner's reference, including taken data.
    pub fn releaseOwner(self: *References, index: u32) Error!bool {
        const bit = try ownerBit(index);
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous & bit == 0) return error.NoReference;
            const next = previous & ~bit;
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return next == 0;
        }
    }

    pub fn count(self: *const References) u32 {
        const value = self.value.load(.acquire);
        return (value >> 16) + @popCount(value & owner_mask);
    }
};

test "ownership: reaping a dead borrower preserves live owners and history" {
    var refs: References = .{};
    refs.initLoan();
    try std.testing.expect(try refs.retainOwner(0));
    try std.testing.expect(try refs.retainOwner(1));
    try std.testing.expect(!try refs.retainOwner(1));
    try std.testing.expectEqual(@as(u32, 3), refs.count());
    try std.testing.expect(!try refs.releaseOwner(0));
    try std.testing.expectEqual(@as(u32, 2), refs.count());
    try std.testing.expectError(error.NoReference, refs.releaseOwner(0));
    try std.testing.expect(!try refs.releaseProducer());
    try std.testing.expect(try refs.releaseOwner(1));
    try std.testing.expectEqual(@as(u32, 0), refs.count());
}

test "ownership: queue to borrower transfer keeps one canonical reference" {
    var refs: References = .{};
    refs.initLoan();
    try refs.transferToOwner(15);
    try std.testing.expectEqual(@as(u32, 1), refs.count());
    try std.testing.expectError(error.NoReference, refs.releaseProducer());
    try std.testing.expect(try refs.releaseOwner(15));
    try std.testing.expectError(error.NoReference, refs.retainOwner(0));
}

test "ownership: invalid owners and overflow leave the word unchanged" {
    var refs: References = .{};
    refs.initLoan();
    try std.testing.expectError(error.InvalidOwner, refs.retainOwner(16));
    try std.testing.expectError(error.InvalidOwner, refs.releaseOwner(16));
    try refs.retainProducer(max_producers - 1);
    try std.testing.expectError(error.TooManyReferences, refs.retainProducer(1));
    try std.testing.expectEqual(max_producers, refs.count());
}
