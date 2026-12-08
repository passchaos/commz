const std = @import("std");
const middleware = @import("../middleware.zig");
const cdr = @import("ddsz").cdr;

test "middleware: typed publish reuses encoding storage after warmup" {
    const Message = struct { id: u32, value: u64, text: []const u8 };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var mw = try middleware.Middleware.init(failing.allocator(), .{ .backend = .local });
    defer mw.deinit();
    var topic = try mw.createTypedTopic(Message, .{
        .name = "middleware/typed-reuse",
        .block_count = 16,
        .ring_capacity = 16,
        .max_subscribers = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer topic.deinit();
    try topic.publish(.{ .id = 1, .value = 2, .text = "warm" });
    const warm = (try topic.raw.take(std.testing.allocator)).?;
    std.testing.allocator.free(warm.payload);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    defer {
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
    }
    for (0..64) |index| {
        try topic.publish(.{ .id = @intCast(index), .value = index * 7, .text = "warm" });
        const sample = (try topic.raw.take(std.testing.allocator)).?;
        defer std.testing.allocator.free(sample.payload);
        const header = try cdr.parseEncapsulation(sample.payload);
        var decoder = cdr.Decoder.initWithVersion(sample.payload[cdr.ENCAPSULATION_SIZE..], header.representation.endian(), header.representation.version());
        const decoded = try cdr.decodeAlloc(&decoder, Message, std.testing.allocator);
        defer cdr.freeDecoded(Message, &decoded, std.testing.allocator);
        try std.testing.expectEqual(@as(u32, @intCast(index)), decoded.id);
        try std.testing.expectEqual(@as(u64, index * 7), decoded.value);
        try std.testing.expectEqualStrings("warm", decoded.text);
    }
    try std.testing.expect(!failing.has_induced_failure);
}
