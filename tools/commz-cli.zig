//! commz-cli: inspect local topics through the discovery broker.
//!
//! Usage:
//!   commz-cli --broker /tmp/commz-broker.sock list
//!   commz-cli --broker /tmp/commz-broker.sock stats <topic>
//!   commz-cli --broker /tmp/commz-broker.sock reap <topic>

const std = @import("std");
const commz = @import("commz");

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;
    const args = init.args.vector;

    var broker_path: []const u8 = "/tmp/commz-broker.sock";
    var command: []const u8 = "list";
    var topic_name: []const u8 = "";

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = std.mem.span(args[index]);
        if (std.mem.eql(u8, arg, "--broker")) {
            index += 1;
            if (index >= args.len) return error.MissingValue;
            broker_path = std.mem.span(args[index]);
        } else if (std.mem.eql(u8, arg, "list")) {
            command = "list";
        } else if (std.mem.eql(u8, arg, "stats") or std.mem.eql(u8, arg, "reap")) {
            command = arg;
            index += 1;
            if (index >= args.len) return error.MissingValue;
            topic_name = std.mem.span(args[index]);
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("usage: commz-cli [--broker PATH] list|stats TOPIC|reap TOPIC\n", .{});
            return;
        } else {
            return error.UnknownArgument;
        }
    }

    const client = commz.discovery.BrokerClient.init(broker_path);
    if (std.mem.eql(u8, command, "list")) {
        const entries = try client.list(allocator);
        defer {
            for (entries) |entry| allocator.free(entry.name);
            allocator.free(entries);
        }
        std.debug.print("{s:<28} {s:>10} {s:>10} {s:>8} {s:>6} {s:>6} {s:>6}\n", .{
            "name", "segment", "block", "count", "ring", "subs", "hist",
        });
        for (entries) |entry| {
            std.debug.print("{s:<28} {d:>10} {d:>10} {d:>8} {d:>6} {d:>6} {d:>6}\n", .{
                entry.name,
                entry.segment_id,
                entry.block_size,
                entry.block_count,
                entry.ring_capacity,
                entry.max_subscribers,
                entry.history_depth,
            });
        }
        return;
    }

    var offer = (try client.lookup(topic_name)) orelse {
        std.debug.print("topic not found: {s}\n", .{topic_name});
        return error.TopicNotFound;
    };
    defer offer.close();
    const topic = try commz.shm.Topic.attach(allocator, offer.fd, .{});
    offer.fd = -1;
    defer topic.deinit();

    if (std.mem.eql(u8, command, "stats")) {
        const stats = topic.stats();
        std.debug.print(
            "name={s} segment={d} free={d} outstanding={d} published={d} dropped={d} queued={d} ring={d}\n",
            .{
                topic.name(),
                stats.segment_id,
                stats.free_blocks,
                stats.outstanding_blocks,
                stats.published_total,
                stats.dropped_total,
                stats.queued,
                stats.ring_capacity,
            },
        );
    } else if (std.mem.eql(u8, command, "reap")) {
        const reclaimed = topic.reclaimIfStale();
        const reaped = topic.reapDeadSubscribers();
        std.debug.print("name={s} reclaimed={} reaped_subscribers={d}\n", .{ topic.name(), reclaimed, reaped });
    }
}
