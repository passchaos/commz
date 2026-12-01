//! Isolated owned-sample CDR2 benchmark; inputs match codec_bench.cpp.
const std = @import("std");
const cdr = @import("cdr");
const Sample = struct { prefix: u32, values: []const u64, tail: u32 };

fn monotonicNanos() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.next();
    const mode = args.next() orelse "encode";
    const iterations = if (args.next()) |arg| try std.fmt.parseInt(u64, arg, 10) else 1_000_000;
    const count = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 128;
    const allocator = std.heap.c_allocator;
    const elements = try allocator.alloc(u64, count);
    defer allocator.free(elements);
    for (elements, 0..) |*value, index| value.* = index + 1;
    var sample = Sample{ .prefix = 42, .values = elements, .tail = 99 };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.ensureTotalCapacityPrecise(allocator, count * 8 + 32);
    var enc = cdr.Encoder.initWithVersion(allocator, &bytes, .little, .v2);
    try enc.write(sample);
    const size = bytes.items.len;
    if (std.mem.eql(u8, mode, "dump")) {
        for (bytes.items) |byte| std.debug.print("{x:0>2}", .{byte});
        std.debug.print("\n", .{});
        return;
    }
    var checksum: u64 = 0;
    const start = monotonicNanos();
    for (0..iterations) |index| {
        if (std.mem.eql(u8, mode, "encode")) {
            sample.prefix = @truncate(index);
            bytes.clearRetainingCapacity();
            try enc.write(sample);
            asm volatile (""
                :
                : [pointer] "r" (bytes.items.ptr),
                : .{ .memory = true });
            checksum +%= bytes.items.len;
        } else if (std.mem.eql(u8, mode, "decode")) {
            var dec = cdr.Decoder.initWithVersion(bytes.items, .little, .v2);
            const value = try cdr.decodeAlloc(&dec, Sample, allocator);
            std.mem.doNotOptimizeAway(value);
            checksum +%= value.tail;
            cdr.freeDecoded(Sample, &value, allocator);
        } else return error.InvalidMode;
    }
    const elapsed = monotonicNanos() - start;
    std.debug.print("ddsz mode={s} count={d} bytes={d} iterations={d} ns_per_sample={d:.2} checksum={d}\n", .{
        mode, count, size, iterations, @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(iterations)), checksum,
    });
}
