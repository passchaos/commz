//! Single-process IPC demo: loan a shared-memory block, publish it, take it on
//! the subscriber side and release the reference.

const std = @import("std");
const commz = @import("commz");

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{}){};
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var topic = try commz.shm.Topic.create(allocator, .{
        .name = "demo/topic",
        .block_size = 4096,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer topic.deinit();

    var publisher = topic.publisher();
    var subscriber = topic.subscriber();

    var loan = try publisher.loan();
    @memcpy(loan.payload[0..5], "hello");
    try loan.setLength(5);
    const result = try publisher.publish(&loan);
    if (result != .published) return error.PublishFailed;

    var received = (try subscriber.take()) orelse return error.NoSample;
    defer received.release();

    std.debug.print("topic={s} segment={d} payload={s} queued={d}\n", .{
        topic.name(),
        topic.segmentId(),
        received.payload,
        topic.stats().queued,
    });
}
