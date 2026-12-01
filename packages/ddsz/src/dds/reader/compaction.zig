//! Reader queue compaction policy and mixed arena/owned-buffer relocation.
const std = @import("std");

const min_entries = 4096;
const min_bytes = 16 * 1024 * 1024;

pub fn needed(entries: anytype, head: usize, arena_len: usize) bool {
    if (head == 0 or head >= entries.len) return false;
    if (head > min_entries) return true;
    // An owned buffer's offset does not describe the arena. Avoid scanning
    // the queue on each access; metadata compaction will reclaim it later.
    const dead_bytes = if (entries[head].owned == null) entries[head].offset else 0;
    return arena_len > min_bytes and dead_bytes > 0 and dead_bytes >= arena_len - dead_bytes;
}

pub const Result = struct { entries: usize, bytes: usize };

pub fn relocate(entries: anytype, arena: []u8, head: usize) Result {
    // The first live entry may own a reassembled buffer. Only arena-backed
    // entries participate in the arena offset calculation and rebasing.
    var base = arena.len;
    if (arena.len > 0) {
        // Queue order preserves arena append order, including after masked
        // removals and loan-prefix extraction. Stop at the first arena entry.
        for (entries[head..]) |entry| {
            if (entry.owned == null) {
                base = entry.offset;
                break;
            }
        }
    }
    const bytes = arena.len - base;
    if (base > 0) {
        std.mem.copyForwards(u8, arena[0..bytes], arena[base..]);
        for (entries[head..]) |*entry| {
            if (entry.owned == null) entry.offset -= base;
        }
    }
    const live = entries.len - head;
    std.mem.copyForwards(@TypeOf(entries[0]), entries[0..live], entries[head..]);
    return .{ .entries = live, .bytes = bytes };
}

const Entry = struct { offset: usize, owned: ?[]u8 = null };

test "large live arena does not force relocation after one consumed sample" {
    var entries: [5000]Entry = undefined;
    for (&entries, 0..) |*entry, i| entry.* = .{ .offset = i * 4096 };
    const arena_len = entries.len * 4096;
    try std.testing.expect(!needed(&entries, 1, arena_len));
    try std.testing.expect(!needed(&entries, 2499, arena_len));
    try std.testing.expect(needed(&entries, 2500, arena_len));
}

test "relocation reclaims arena prefix with owned buffers before and after live arena data" {
    var arena = "deadlive".*;
    var owned = "own".*;
    var entries = [_]Entry{
        .{ .offset = 0 },
        .{ .offset = 0, .owned = &owned },
        .{ .offset = 4 },
        .{ .offset = 0, .owned = &owned },
    };
    const result = relocate(&entries, &arena, 1);
    try std.testing.expectEqual(@as(usize, 3), result.entries);
    try std.testing.expectEqualStrings("live", arena[0..result.bytes]);
    try std.testing.expectEqual(@as(usize, 0), entries[1].offset);
    try std.testing.expectEqualStrings("own", entries[0].owned.?);
    try std.testing.expectEqualStrings("own", entries[2].owned.?);
}
