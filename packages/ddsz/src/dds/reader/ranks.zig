//! DDS SampleInfo ranks for the remaining queue.
const std = @import("std");
pub const Ranks = struct { sample: u32, instance: u32, generation: i32, absolute_generation: i32 };
pub fn calculate(entries: anytype, head: usize, index: usize, unkeyed: usize, generations: anytype) Ranks {
    const entry = entries[index];
    // A queue containing only the unkeyed instance has no distinct
    // instance ranks to discover. Avoid scanning the suffix per take.
    if (entry.key_hash == null and unkeyed == entries.len - head) {
        return .{ .sample = @intCast(entries.len - index - 1), .instance = 0, .generation = 0, .absolute_generation = @intCast(entry.generation) };
    }
    var sample_rank: u32 = 0;
    var instance_rank: u32 = 0;
    var seen: [16][16]u8 = undefined;
    var seen_count: usize = 0;
    var i = index + 1;
    while (i < entries.len) : (i += 1) {
        const other = entries[i];
        const same_instance = if (entry.key_hash) |key|
            (other.key_hash != null and std.mem.eql(u8, &key, &other.key_hash.?))
        else
            other.key_hash == null;
        if (same_instance) {
            sample_rank += 1;
            continue;
        }
        const other_key = other.key_hash orelse [_]u8{0} ** 16;
        var already = false;
        for (seen[0..seen_count]) |existing| {
            if (std.mem.eql(u8, &existing, &other_key)) {
                already = true;
                break;
            }
        }
        if (!already and seen_count < seen.len) {
            seen[seen_count] = other_key;
            seen_count += 1;
            instance_rank += 1;
        }
    }
    const absolute_generation: i32 = @intCast(entry.generation);
    const latest_generation: u32 = if (entry.key_hash) |key|
        generations.get(key) orelse entry.generation
    else
        entry.generation;
    const generation_rank: i32 = @as(i32, @intCast(latest_generation)) - absolute_generation;
    return .{ .sample = sample_rank, .instance = instance_rank, .generation = generation_rank, .absolute_generation = absolute_generation };
}

const TestEntry = struct { key_hash: ?[16]u8 = null, generation: u32 = 0 };
test "unkeyed ranks retain unread suffix count after queue-head advances" {
    const entries = [_]TestEntry{.{}} ** 8;
    const generations: std.AutoHashMapUnmanaged([16]u8, u32) = .empty;
    for (3..8) |i| {
        const ranks = calculate(&entries, 3, i, 5, &generations);
        try std.testing.expectEqual(@as(u32, @intCast(7 - i)), ranks.sample);
        try std.testing.expectEqual(@as(u32, 0), ranks.instance);
        try std.testing.expectEqual(@as(i32, 0), ranks.generation);
    }
}
test "mixed keyed and unkeyed ranks preserve instance and generation counters" {
    const key = [_]u8{1} ** 16;
    const other = [_]u8{2} ** 16;
    const entries = [_]TestEntry{ .{}, .{ .key_hash = key, .generation = 1 }, .{}, .{ .key_hash = other, .generation = 2 }, .{ .key_hash = key, .generation = 3 } };
    var generations: std.AutoHashMapUnmanaged([16]u8, u32) = .empty;
    defer generations.deinit(std.testing.allocator);
    try generations.put(std.testing.allocator, key, 4);
    const unkeyed = calculate(&entries, 0, 0, 2, &generations);
    try std.testing.expectEqual(@as(u32, 1), unkeyed.sample);
    try std.testing.expectEqual(@as(u32, 2), unkeyed.instance);
    const keyed = calculate(&entries, 0, 1, 2, &generations);
    try std.testing.expectEqual(@as(u32, 1), keyed.sample);
    try std.testing.expectEqual(@as(u32, 2), keyed.instance);
    try std.testing.expectEqual(@as(i32, 3), keyed.generation);
    try std.testing.expectEqual(@as(i32, 1), keyed.absolute_generation);
}
