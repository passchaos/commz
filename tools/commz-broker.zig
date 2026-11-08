//! commz-broker: run the local discovery broker.
//!
//! Usage: commz-broker [--path /tmp/commz-broker.sock] [--ttl-ms 30000]

const std = @import("std");
const commz = @import("commz");

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;
    const args = init.args.vector;
    var path: []const u8 = "/tmp/commz-broker.sock";
    var ttl_ns: u64 = 30 * std.time.ns_per_s;

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = std.mem.span(args[index]);
        if (std.mem.eql(u8, arg, "--path")) {
            index += 1;
            if (index >= args.len) return error.MissingValue;
            path = std.mem.span(args[index]);
        } else if (std.mem.eql(u8, arg, "--ttl-ms")) {
            index += 1;
            if (index >= args.len) return error.MissingValue;
            ttl_ns = (try std.fmt.parseInt(u64, std.mem.span(args[index]), 10)) * std.time.ns_per_ms;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("usage: commz-broker [--path PATH] [--ttl-ms N]\n", .{});
            return;
        } else {
            return error.UnknownArgument;
        }
    }

    const broker = try commz.discovery.Broker.init(allocator, path);
    defer broker.deinit();
    std.debug.print("commz-broker listening on {s} (ttl={d}ms)\n", .{ path, ttl_ns / std.time.ns_per_ms });
    try broker.runWithTtl(ttl_ns);
}
