//! Direct-handoff owner word for ABI minor 16.
//! One atomic word records the producer/process or consumer/slot epoch.
const std = @import("std");
const builtin = @import("builtin");

pub const State = enum(u2) { free = 0, loaned = 1, published = 2, reading = 3 };
pub const Kind = enum { producer, consumer };
pub const Actor = struct { index: u5, generation: u32, kind: Kind };
pub const Decoded = struct { state: State, actor: ?Actor };
pub const Error = error{InvalidOwnership};
const role_bit: u32 = 1 << 7;
const allowed_flags: u32 = 3 | (31 << 2) | role_bit;

pub inline fn encodeFor(state: State, actor: ?Actor, comptime endian: std.builtin.Endian) Error!u64 {
    var generation: u32 = 0;
    var flags: u32 = @intFromEnum(state);
    switch (state) {
        .free => if (actor != null) return error.InvalidOwnership,
        .published, .loaned, .reading => {
            const owner = actor orelse {
                if (state == .published) return if (endian == .little) @as(u64, flags) << 32 else flags;
                return error.InvalidOwnership;
            };
            if (owner.generation == 0) return error.InvalidOwnership;
            if ((state == .loaned) != (owner.kind == .producer)) return error.InvalidOwnership;
            generation = owner.generation;
            flags |= @as(u32, owner.index) << 2;
            if (owner.kind == .consumer) flags |= role_bit;
        },
    }
    // refcount/state occupy adjacent u32 fields at offsets 16/20. Epoch
    // replaces the unused direct refcount; state/actor flags use the latter.
    return if (endian == .little)
        @as(u64, generation) | (@as(u64, flags) << 32)
    else
        (@as(u64, generation) << 32) | flags;
}

pub inline fn decodeFor(word: u64, comptime endian: std.builtin.Endian) Error!Decoded {
    const generation: u32 = @truncate(if (endian == .little) word else word >> 32);
    const flags: u32 = @truncate(if (endian == .little) word >> 32 else word);
    if (flags & ~allowed_flags != 0) return error.InvalidOwnership;
    const state: State = @enumFromInt(flags & 3);
    switch (state) {
        .free => {
            if (generation != 0 or flags != 0) return error.InvalidOwnership;
            return .{ .state = state, .actor = null };
        },
        .published, .loaned, .reading => {
            if (state == .published and generation == 0) {
                if (flags != 2) return error.InvalidOwnership;
                return .{ .state = state, .actor = null };
            }
            if (generation == 0) return error.InvalidOwnership;
            const kind: Kind = if (flags & role_bit != 0) .consumer else .producer;
            if ((state == .loaned) != (kind == .producer)) return error.InvalidOwnership;
            return .{ .state = state, .actor = .{ .index = @intCast((flags >> 2) & 31), .generation = generation, .kind = kind } };
        },
    }
}

pub inline fn encode(state: State, actor: ?Actor) Error!u64 {
    return encodeFor(state, actor, builtin.cpu.arch.endian());
}
pub inline fn decode(word: u64) Error!Decoded {
    return decodeFor(word, builtin.cpu.arch.endian());
}

test "direct owner: epochs and roles occupy the declared native fields" {
    const actor: Actor = .{ .index = 31, .generation = std.math.maxInt(u32), .kind = .consumer };
    inline for (.{ .little, .big }) |endian| {
        const word = try encodeFor(.reading, actor, endian);
        const parsed = try decodeFor(word, endian);
        try std.testing.expectEqual(State.reading, parsed.state);
        try std.testing.expectEqual(actor, parsed.actor.?);
        const epoch: u32 = @truncate(if (endian == .little) word else word >> 32);
        const flags: u32 = @truncate(if (endian == .little) word >> 32 else word);
        try std.testing.expectEqual(actor.generation, epoch);
        try std.testing.expectEqual(@as(u32, 3 | (31 << 2) | role_bit), flags);
    }
    try std.testing.expectEqual(@as(u64, 0), try encode(.free, null));
}

test "direct owner: malformed states cannot impersonate an owner" {
    try std.testing.expectError(error.InvalidOwnership, encode(.loaned, null));
    try std.testing.expectError(error.InvalidOwnership, encode(.reading, .{ .index = 0, .generation = 1, .kind = .producer }));
    try std.testing.expectError(error.InvalidOwnership, encode(.loaned, .{ .index = 0, .generation = 0, .kind = .producer }));
    try std.testing.expectError(error.InvalidOwnership, decodeFor(@as(u64, 1) << 40, .little));
    try std.testing.expectError(error.InvalidOwnership, decodeFor(@as(u64, 1) << 32, .little));
    try std.testing.expectError(error.InvalidOwnership, decodeFor(1, .little));
}

test "direct owner: queued epochs distinguish a retired consumer from its successor" {
    const old: Actor = .{ .index = 0, .generation = 7, .kind = .consumer };
    var next = old;
    next.generation += 1;
    try std.testing.expect(try encode(.published, old) != try encode(.published, next));
    try std.testing.expectEqual(old, (try decode(try encode(.published, old))).actor.?);
    try std.testing.expect((try decode(try encode(.published, null))).actor == null);
    try std.testing.expectError(error.InvalidOwnership, encode(.published, .{ .index = 0, .generation = 1, .kind = .producer }));
}
