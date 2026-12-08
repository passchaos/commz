const std = @import("std");
const ipc = @import("ipc");
const ddsz = @import("ddsz");

pub fn writer(qos: ipc.core.qos.Qos) ddsz.dds.qos.WriterQos {
    return .{
        .reliability = .{ .kind = if (qos.reliability == .reliable) .reliable else .best_effort },
        .durability = .{ .kind = if (qos.durability == .transient_local) .transient_local else .volatile_ },
        .history = .{
            .kind = if (qos.history == .keep_all) .keep_all else .keep_last,
            .depth = @intCast(@min(qos.depth, std.math.maxInt(i32))),
        },
        .deadline = durationOrInfinite(qos.deadline_ns),
        .lifespan = durationOrInfinite(qos.lifespan_ns),
        .liveliness = .{
            .kind = if (qos.liveliness == .automatic) .automatic else .manual_by_participant,
            .lease_duration = durationOrInfinite(qos.liveliness_lease_ns),
        },
    };
}

pub fn reader(qos: ipc.core.qos.Qos) ddsz.dds.qos.ReaderQos {
    return .{
        .reliability = .{ .kind = if (qos.reliability == .reliable) .reliable else .best_effort },
        .durability = .{ .kind = if (qos.durability == .transient_local) .transient_local else .volatile_ },
        .history = .{
            .kind = if (qos.history == .keep_all) .keep_all else .keep_last,
            .depth = @intCast(@min(qos.depth, std.math.maxInt(i32))),
        },
        .deadline = durationOrInfinite(qos.deadline_ns),
        .liveliness = .{
            .kind = if (qos.liveliness == .automatic) .automatic else .manual_by_participant,
            .lease_duration = durationOrInfinite(qos.liveliness_lease_ns),
        },
    };
}

fn durationOrInfinite(ns: ?u64) ddsz.rtps.types.Duration {
    if (ns) |value| {
        // RTPS reserves max-i32 seconds for infinite duration. Finite values
        // outside its representable range use the same sentinel as null.
        const infinite_ns = @as(u64, std.math.maxInt(i32)) * std.time.ns_per_s;
        if (value >= infinite_ns) return ddsz.rtps.types.Duration.infinite;
        return ddsz.rtps.types.Duration.fromNanos(@intCast(value));
    }
    return ddsz.rtps.types.Duration.infinite;
}
