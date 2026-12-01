const std = @import("std");

fn mono() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn bench(comptime name: []const u8, iters: usize, size: usize, ctx: anytype, comptime run: fn (@TypeOf(ctx), usize, []u8) void) void {
    var samples = std.heap.smp_allocator.alloc(u64, iters) catch return;
    defer std.heap.smp_allocator.free(samples);
    for (0..iters) |i| {
        const buf = std.heap.smp_allocator.alloc(u8, size) catch return;
        defer std.heap.smp_allocator.free(buf);
        const t0 = mono();
        run(ctx, i, buf);
        samples[i] = mono() - t0;
    }
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    std.debug.print("{s}: p50 {d} ns  p90 {d} ns\n", .{ name, samples[iters / 2], samples[iters * 9 / 10] });
}

fn copyOnly(_: void, _: usize, buf: []u8) void {
    @memset(buf, 0x5a);
}

const Bump = struct { arena: []u8, off: *usize };
fn bumpCopy(ctx: Bump, _: usize, _: []u8) void {
    const off = ctx.off.*;
    @memset(ctx.arena[off .. off + 65536], 0x5a);
    ctx.off.* = off + 65536;
}

fn hotCopy(ctx: []u8, _: usize, _: []u8) void {
    @memset(ctx, 0x5a);
}

pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    // 1. per-iteration 64 KiB allocation + touch
    bench("alloc64k+touch", 200, 65536, {}, copyOnly);
    // 2. bump within a preallocated 8 MiB arena, fresh 64 KiB each time
    const arena = try gpa.alloc(u8, 8 * 1024 * 1024);
    defer gpa.free(arena);
    var off: usize = 0;
    bench("bump fresh 64k", 64, 65536, Bump{ .arena = arena, .off = &off }, bumpCopy);
    // 3. same 64 KiB buffer repeatedly (hot)
    const hot = try gpa.alloc(u8, 65536);
    defer gpa.free(hot);
    bench("hot 64k copy", 200, 65536, hot, hotCopy);
}
