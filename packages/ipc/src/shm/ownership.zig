//! One atomic word for block state, queued owners, held owners and history.
const std = @import("std");
const native_little = @import("builtin").cpu.arch.endian() == .little;

pub const max_owners: u32 = 16;
pub const State = enum(u2) { free, loaned, published, taken };
const state_shift = if (native_little) 32 else 0;
const state_mask: u64 = @as(u64, 3) << state_shift;
const queued_shift = if (native_little) 0 else 32;
const held_shift = if (native_little) 16 else 48;
const producer_shift = if (native_little) 34 else 2;
const producer_unit: u64 = 1 << producer_shift;
const producer_mask: u64 = 0xffff << producer_shift;
const queued_mask: u64 = 0xffff << queued_shift;
const held_mask: u64 = 0xffff << held_shift;
const references_mask = producer_mask | queued_mask | held_mask;
const max_producers: u32 = std.math.maxInt(u16);
/// Fan-out never uses `taken` for ordinary ownership. Its empty word marks a
/// retired block and cannot be claimed by a new producer.
pub const retired_word: u64 = @as(u64, @intFromEnum(State.taken)) << state_shift;
pub const Error = error{ InvalidOwner, NoReference, TooManyReferences, InvalidState, AlreadyQueued };

pub const References = extern struct {
    value: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn initLoan(self: *References) void {
        self.value.store(producer_unit | (@as(u64, @intFromEnum(State.loaned)) << state_shift), .release);
    }

    pub fn claimLoan(self: *References) bool {
        const loan_word = producer_unit | (@as(u64, @intFromEnum(State.loaned)) << state_shift);
        return self.value.cmpxchgStrong(0, loan_word, .acq_rel, .acquire) == null;
    }

    /// The publisher exclusively owns a validated loan until the ring head
    /// store; batch publication can initialize all queue bits at once.
    pub fn publishWithQueues(self: *References, owners: u16) void {
        self.value.store(producer_unit | (@as(u64, owners) << queued_shift) |
            (@as(u64, @intFromEnum(State.published)) << state_shift), .release);
    }

    pub fn state(self: *const References) State {
        return @enumFromInt((self.value.load(.acquire) & state_mask) >> state_shift);
    }

    pub fn publish(self: *References) Error!void {
        var previous = self.value.load(.acquire);
        while (true) {
            if ((previous & state_mask) >> state_shift != @intFromEnum(State.loaned)) return error.InvalidState;
            const next = (previous & ~state_mask) | (@as(u64, @intFromEnum(State.published)) << state_shift);
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return;
        }
    }

    fn bit(index: u32, shift: u6) Error!u64 {
        if (index >= max_owners) return error.InvalidOwner;
        return @as(u64, 1) << (@as(u6, @intCast(index)) + shift);
    }

    pub fn reserveQueues(self: *References, owners: u16) Error!void {
        const bits = @as(u64, owners) << queued_shift;
        if (bits == 0) return;
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous & references_mask == 0) return error.NoReference;
            if (previous & bits != 0) return error.AlreadyQueued;
            if (self.value.cmpxchgWeak(previous, previous | bits, .acq_rel, .acquire)) |actual| previous = actual else return;
        }
    }

    pub fn retainProducer(self: *References, amount: u32) Error!void {
        if (amount == 0) return;
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous & references_mask == 0) return error.NoReference;
            const producer_count = (previous & producer_mask) >> producer_shift;
            if (amount > max_producers - producer_count) return error.TooManyReferences;
            const next = previous + @as(u64, amount) * producer_unit;
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return;
        }
    }

    pub fn releaseProducer(self: *References) Error!bool {
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous & producer_mask == 0) return error.NoReference;
            const next = previous - producer_unit;
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return next & references_mask == 0;
        }
    }

    /// Acquiring a second local view retains the existing canonical bit.
    /// Callers must serialize this with their token's final local release.
    pub fn retainOwner(self: *References, index: u32) Error!bool {
        const owner = try bit(index, held_shift);
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous & references_mask == 0) return error.NoReference;
            if (previous & owner != 0) return false;
            if (self.value.cmpxchgWeak(previous, previous | owner, .acq_rel, .acquire)) |actual| previous = actual else return true;
        }
    }

    /// Queue ownership remains attributed to this slot even if it dies after
    /// popping but before this CAS. A queue and a latched/retained view can
    /// coexist; eviction clears only the queue bit.
    pub fn transferToOwner(self: *References, index: u32) Error!void {
        const queued = try bit(index, queued_shift);
        const held = try bit(index, held_shift);
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous & queued == 0) return error.NoReference;
            const next = (previous & ~queued) | held;
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return;
        }
    }

    pub fn releaseQueue(self: *References, index: u32) Error!bool {
        return self.clear(try bit(index, queued_shift));
    }

    pub fn releaseOwner(self: *References, index: u32) Error!bool {
        return self.clear(try bit(index, held_shift));
    }

    /// Reapers validate slot generation/death first, then clear both of its
    /// categories. Live owners and publisher/history references survive.
    pub fn reapOwner(self: *References, index: u32) Error!bool {
        return self.clear((try bit(index, queued_shift)) | (try bit(index, held_shift)));
    }

    fn clear(self: *References, bits: u64) Error!bool {
        var previous = self.value.load(.acquire);
        while (true) {
            if (previous & bits == 0) return error.NoReference;
            const next = previous & ~bits;
            if (self.value.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| previous = actual else return next & references_mask == 0;
        }
    }

    pub fn hasOwner(self: *const References, index: u32) bool {
        const owner = bit(index, held_shift) catch return false;
        return self.value.load(.acquire) & owner != 0;
    }

    pub fn count(self: *const References) u32 {
        const value = self.value.load(.acquire);
        return @as(u32, @intCast((value & producer_mask) >> producer_shift)) +
            @popCount(value & queued_mask) + @popCount(value & held_mask);
    }
};

test "queued and retained views coexist; eviction preserves held data" {
    var refs: References = .{};
    refs.initLoan();
    try refs.publish();
    try refs.reserveQueues(3);
    try std.testing.expect(try refs.retainOwner(0));
    try std.testing.expectEqual(@as(u32, 4), refs.count());
    try std.testing.expect(!try refs.releaseQueue(0));
    try std.testing.expectEqual(@as(u32, 3), refs.count());
    try std.testing.expectError(error.NoReference, refs.releaseQueue(0));
    try std.testing.expect(!try refs.reapOwner(1));
    try std.testing.expect(!try refs.releaseProducer());
    try std.testing.expect(try refs.releaseOwner(0));
    try std.testing.expectEqual(@as(u32, 0), refs.count());
    try std.testing.expectError(error.NoReference, refs.retainOwner(0));
}

test "crash before or after queue transfer preserves the live owner" {
    for ([_]bool{ false, true }) |transferred| {
        var refs: References = .{};
        refs.initLoan();
        try refs.publish();
        try refs.reserveQueues(3);
        try refs.transferToOwner(1);
        if (transferred) try refs.transferToOwner(0);
        try std.testing.expect(!try refs.releaseProducer());
        try std.testing.expect(!try refs.reapOwner(0));
        try std.testing.expectEqual(@as(u32, 1), refs.count());
        try std.testing.expect(try refs.releaseOwner(1));
    }
}

test "repeated local views share one canonical held reference" {
    var refs: References = .{};
    refs.initLoan();
    try refs.publish();
    try refs.reserveQueues(1 << 15);
    try std.testing.expect(try refs.retainOwner(15));
    try refs.transferToOwner(15);
    try std.testing.expect(!try refs.retainOwner(15));
    try std.testing.expectEqual(@as(u32, 2), refs.count());
    try std.testing.expectError(error.NoReference, refs.transferToOwner(15));
    try std.testing.expect(!try refs.releaseProducer());
    try std.testing.expect(try refs.releaseOwner(15));
}

test "queue duplicates, owner bounds and producer overflow are rejected" {
    var refs: References = .{};
    refs.initLoan();
    try refs.publish();
    try refs.reserveQueues(1);
    try std.testing.expectError(error.AlreadyQueued, refs.reserveQueues(1));
    try std.testing.expectError(error.InvalidOwner, refs.transferToOwner(16));
    try std.testing.expectError(error.InvalidOwner, refs.reapOwner(16));
    try refs.retainProducer(max_producers - 1);
    const before = refs.value.load(.acquire);
    try std.testing.expectError(error.TooManyReferences, refs.retainProducer(1));
    try std.testing.expectEqual(before, refs.value.load(.acquire));
    try std.testing.expectEqual(State.published, refs.state());
}
