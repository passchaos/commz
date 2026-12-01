//! Reliable XCDR2 peers for generated final/mutable collection types.
const std = @import("std");
const ddsz = @import("ddsz");
const generated = @import("types.zig").collections;

fn sample(comptime T: type, empty: bool) T {
    const mutable = @hasDecl(T, "xtypes_mutable_inner");
    const Inner = if (mutable) T.xtypes_mutable_inner else T;
    const value: Inner = if (empty) .{ .ints = &.{}, .wide = &.{}, .text = &.{}, .cells = &.{}, .colors = &.{}, .nested = &.{}, .pairs = &.{}, .tail = 99 } else .{
        .ints = &.{ 1, -2, 3 },
        .wide = &.{ 0x1122334455667788, 0x9988776655443322 },
        .text = &.{ .{ .value = "one" }, .{ .value = "xy" } },
        .cells = &.{ .{ .value = 7, .label = .{ .value = "cell" } }, .{ .value = 9, .label = .{ .value = "x" } } },
        .colors = &.{ .RED, .BLUE },
        .nested = &.{ &.{ 1, -2, 3 }, &.{} },
        .pairs = &.{ .{ .value = .{ 10, 11 } }, .{ .value = .{ 12, 13 } } },
        .tail = 99,
    };
    return if (mutable) .{ .value = value } else value;
}

fn valid(value: anytype) bool {
    const v = if (@hasDecl(@TypeOf(value), "xtypes_mutable_inner")) value.value else value;
    if (v.tail != 99) return false;
    if (v.ints.len == 0) return v.wide.len == 0 and v.text.len == 0 and v.cells.len == 0 and v.colors.len == 0 and v.nested.len == 0 and v.pairs.len == 0;
    return std.mem.eql(i32, v.ints, &.{ 1, -2, 3 }) and std.mem.eql(u64, v.wide, &.{ 0x1122334455667788, 0x9988776655443322 }) and
        v.text.len == 2 and std.mem.eql(u8, v.text[0].value, "one") and std.mem.eql(u8, v.text[1].value, "xy") and
        v.cells.len == 2 and v.cells[0].value == 7 and v.cells[1].value == 9 and std.mem.eql(u8, v.cells[0].label.value, "cell") and std.mem.eql(u8, v.cells[1].label.value, "x") and
        v.colors.len == 2 and v.colors[0] == .RED and v.colors[1] == .BLUE and v.nested.len == 2 and std.mem.eql(i32, v.nested[0], &.{ 1, -2, 3 }) and v.nested[1].len == 0 and
        v.pairs.len == 2 and std.mem.eql(u32, &v.pairs[0].value, &.{ 10, 11 }) and std.mem.eql(u32, &v.pairs[1].value, &.{ 12, 13 });
}

pub fn run(mode: []const u8, participant: *ddsz.Participant, allocator: std.mem.Allocator, seconds: u64) !bool {
    inline for (.{ generated.Sequences, generated.MutableSequences }) |T| {
        const suffix = if (T == generated.Sequences) "" else "-mutable";
        const name = if (T == generated.Sequences) generated.SequencesTypeName else generated.MutableSequencesTypeName;
        const topic = if (T == generated.Sequences) "ddsz/collections" else "ddsz/collections_mutable";
        if (std.mem.eql(u8, mode, "publish-collections" ++ suffix)) {
            var writer = try ddsz.TypedWriter(T).init(participant, topic, name, .{ .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 32 }, .data_representation = 2 } });
            defer writer.deinit();
            const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
            var count: u32 = 0;
            while (ddsz.rtps.types.monotonicNanos() < deadline) {
                try participant.step(5);
                try writer.write(sample(T, (count & 1) != 0));
                count += 1;
                ddsz.transport.sleepMs(100);
            }
            std.debug.print("collections{s} pub wrote={d} matched={d}\n", .{ suffix, count, writer.matchedCount() });
            return true;
        }
        if (std.mem.eql(u8, mode, "subscribe-collections" ++ suffix)) {
            var reader = try ddsz.TypedReader(T).init(participant, topic, name, .{ .qos = .{ .reliability = .{ .kind = .reliable }, .history = .{ .kind = .keep_last, .depth = 32 }, .data_representation = 2, .type_consistency = .{ .kind = .disallow_type_coercion, .force_type_validation = true } } });
            defer reader.deinit();
            const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
            var count: u32 = 0;
            var empty: u32 = 0;
            var wrong: u32 = 0;
            while (ddsz.rtps.types.monotonicNanos() < deadline) {
                try participant.step(5);
                while (try reader.takeAlloc(allocator)) |value| {
                    defer ddsz.cdr.freeDecoded(T, &value, allocator);
                    if (!valid(value)) wrong += 1 else {
                        count += 1;
                        const v = if (@hasDecl(T, "xtypes_mutable_inner")) value.value else value;
                        if (v.ints.len == 0) empty += 1;
                    }
                }
            }
            std.debug.print("collections{s} sub received={d} empty={d} wrong={d} matched={d}\n", .{ suffix, count, empty, wrong, reader.matchedCount() });
            if (wrong != 0 or empty == 0 or count <= empty) return error.InvalidSamples;
            return true;
        }
    }
    return false;
}
