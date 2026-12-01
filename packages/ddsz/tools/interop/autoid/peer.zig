//! Typed peer for the autoid wire interoperability gate.
const std = @import("std");
const ddsz = @import("ddsz");
const generated = @import("hashed.zig");
const Hashed = generated.demo.Hashed;

pub fn run(mode: []const u8, participant: *ddsz.Participant, allocator: std.mem.Allocator, seconds: u64) !bool {
    if (std.mem.eql(u8, mode, "publish-autoid")) {
        try publish(participant, seconds);
        return true;
    }
    if (std.mem.eql(u8, mode, "subscribe-autoid")) {
        try subscribe(participant, allocator, seconds);
        return true;
    }
    return false;
}

fn publish(participant: *ddsz.Participant, seconds: u64) !void {
    var writer = try ddsz.TypedWriter(Hashed).init(participant, "ddsz/autoid", generated.demo.HashedTypeName, .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 32 },
            .data_representation = 2,
        },
    });
    defer writer.deinit();
    const sample = Hashed{ .value = .{ .first = 42, .second = .{ .value = "hashed" } } };
    const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var count: u32 = 0;
    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        try participant.step(5);
        try writer.write(sample);
        count += 1;
        ddsz.transport.sleepMs(100);
    }
    std.debug.print("autoid pub wrote={d} matched={d}\n", .{ count, writer.matchedCount() });
    if (writer.matchedCount() == 0) return error.NoMatchedReader;
}

fn subscribe(participant: *ddsz.Participant, allocator: std.mem.Allocator, seconds: u64) !void {
    var reader = try ddsz.TypedReader(Hashed).init(participant, "ddsz/autoid", generated.demo.HashedTypeName, .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 32 },
            .data_representation = 2,
            .type_consistency = .{ .kind = .disallow_type_coercion, .force_type_validation = true },
        },
    });
    defer reader.deinit();
    const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var count: u64 = 0;
    var wrong: u64 = 0;
    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        try participant.step(5);
        while (try reader.takeAlloc(allocator)) |value| {
            defer ddsz.cdr.freeDecoded(Hashed, &value, allocator);
            if (value.value.first == 42 and std.mem.eql(u8, value.value.second.value, "hashed")) count += 1 else wrong += 1;
        }
    }
    std.debug.print("autoid sub received={d} wrong={d} matched={d}\n", .{ count, wrong, reader.matchedCount() });
    if (count == 0 or wrong != 0) return error.InvalidSamples;
}
