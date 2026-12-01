const std = @import("std");
const ddsz = @import("ddsz");
const types = @import("types.zig");

pub fn run(mode: []const u8, participant: *ddsz.Participant, allocator: std.mem.Allocator, seconds: u64) !bool {
    inline for (.{ types.ProfileSample, types.MutableProfileSample }) |T| {
        const mutable = T == types.MutableProfileSample;
        const suffix = if (mutable) "-mutable" else "";
        const topic = if (mutable) "ddsz/profile_mutable" else "ddsz/profile";
        const name = if (mutable) "MutableProfileSample" else "ProfileSample";
        if (std.mem.eql(u8, mode, "publish-profile" ++ suffix)) {
            var writer = try ddsz.TypedWriter(T).init(participant, topic, name, .{ .collection_profile = .fast_cdr_2, .qos = .{ .data_representation = 2, .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 32 } } });
            defer writer.deinit();
            var attrs = [_]types.Attrs.Entry{ .{ .key = .{ .value = "alpha" }, .value = 1 }, .{ .key = .{ .value = "beta" }, .value = 2 } };
            var count: u32 = 0;
            const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
            while (ddsz.rtps.types.monotonicNanos() < deadline) {
                try participant.step(5);
                const empty = (count & 1) != 0;
                const value = types.ProfileSample{ .id = 42, .colors = if (empty) &.{} else &.{ .RED, .BLUE }, .attrs = .{ .entries = if (empty) &.{} else &attrs }, .tail = 99 };
                try writer.write(if (mutable) T{ .value = value } else value);
                count += 1;
                ddsz.transport.sleepMs(100);
            }
            std.debug.print("profile{s} pub count={d} matched={d}\n", .{ suffix, count, writer.matchedCount() });
            return true;
        }
        if (std.mem.eql(u8, mode, "subscribe-profile" ++ suffix)) {
            var reader = try ddsz.TypedReader(T).init(participant, topic, name, .{ .collection_profile = .fast_cdr_2, .qos = .{ .data_representation = 2, .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 32 }, .type_consistency = .{ .kind = .allow_type_coercion, .force_type_validation = true, .prevent_type_widening = true } } });
            defer reader.deinit();
            var count: u32 = 0;
            var empty: u32 = 0;
            var wrong: u32 = 0;
            const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
            while (ddsz.rtps.types.monotonicNanos() < deadline) {
                try participant.step(5);
                while (try reader.takeAlloc(allocator)) |value| {
                    defer ddsz.cdr.freeDecoded(T, &value, allocator);
                    const v = if (mutable) value.value else value;
                    const is_empty = v.colors.len == 0;
                    const valid = v.id == 42 and v.tail == 99 and (if (is_empty) v.attrs.entries.len == 0 else v.colors.len == 2 and v.colors[0] == .RED and v.colors[1] == .BLUE and v.attrs.entries.len == 2 and std.mem.eql(u8, v.attrs.entries[0].key.value, "alpha") and v.attrs.entries[0].value == 1 and std.mem.eql(u8, v.attrs.entries[1].key.value, "beta") and v.attrs.entries[1].value == 2);
                    if (!valid) wrong += 1 else {
                        count += 1;
                        if (is_empty) empty += 1;
                    }
                }
            }
            std.debug.print("profile{s} sub count={d} empty={d} wrong={d} matched={d} resolved={d}\n", .{ suffix, count, empty, wrong, reader.matchedCount(), participant.resolvedTypeCount() });
            if (wrong != 0 or empty == 0 or count <= empty) return error.InvalidSamples;
            return true;
        }
    }
    return false;
}
