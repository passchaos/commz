const std = @import("std");

pub const Fallback = enum { disabled, protected, missing_route, short_write };

pub const Stats = struct {
    submitted: u64,
    shared_memory: u64,
    fallback: [@typeInfo(Fallback).@"enum".fields.len]u64,

    pub fn forReason(self: Stats, reason: Fallback) u64 {
        return self.fallback[@intFromEnum(reason)];
    }
};

pub const Counters = struct {
    const Count = std.atomic.Value(u64);
    submitted: Count = .init(0),
    shared_memory: Count = .init(0),
    fallback: [@typeInfo(Fallback).@"enum".fields.len]Count = @splat(.init(0)),

    pub fn record(self: *Counters, submitted: usize, native: usize, reason: ?Fallback) void {
        _ = self.submitted.fetchAdd(submitted, .monotonic);
        _ = self.shared_memory.fetchAdd(native, .monotonic);
        if (reason) |fallback| _ = self.fallback[@intFromEnum(fallback)].fetchAdd(submitted, .monotonic);
    }

    pub fn snapshot(self: *const Counters) Stats {
        var fallback: [@typeInfo(Fallback).@"enum".fields.len]u64 = undefined;
        for (&fallback, &self.fallback) |*out, *value| out.* = value.load(.monotonic);
        return .{
            .submitted = self.submitted.load(.monotonic),
            .shared_memory = self.shared_memory.load(.monotonic),
            .fallback = fallback,
        };
    }
};
