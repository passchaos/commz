const std = @import("std");
const ddsz = @import("ddsz");
const RawTopic = @import("api.zig").RawTopic;

/// Typed topic over a raw backend. Uses ddsz CDR encoding, so generated ROS
/// message types and hand-written ddsz types both work.
pub fn TypedTopic(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        raw: RawTopic,
        encoding_buffer: std.ArrayList(u8) = .empty,

        pub fn publish(self: *Self, value: T) !void {
            if (comptime ddsz.cdr.maxSerializedSize(T)) |body_size| {
                if (try self.raw.tryLoan(@as(usize, body_size) + ddsz.cdr.ENCAPSULATION_SIZE)) |native| {
                    var loan = native;
                    defer loan.discard();
                    var buffer: std.ArrayList(u8) = .{
                        .items = loan.payload[0..0],
                        .capacity = loan.payload.len,
                    };
                    // Any underestimated bound fails locally without asking
                    // the backing allocator to resize shared memory.
                    var fixed = std.heap.FixedBufferAllocator.init(&.{});
                    var encoder = try ddsz.cdr.beginEncapsulated(fixed.allocator(), &buffer, .cdr_le);
                    try encoder.write(value);
                    try self.raw.publishLoan(&loan, buffer.items.len);
                    return;
                }
            }
            self.encoding_buffer.clearRetainingCapacity();
            const buffer = &self.encoding_buffer;
            _ = try ddsz.cdr.beginEncapsulated(self.allocator, buffer, .cdr_le);
            var encoder = ddsz.cdr.Encoder.init(self.allocator, buffer, .little);
            try encoder.write(value);
            try self.raw.publish(buffer.items);
        }

        pub fn take(self: *Self) !?T {
            var sample = (try self.raw.takeView()) orelse return null;
            defer sample.release();
            const payload = sample.payload();
            const header = try ddsz.cdr.parseEncapsulation(payload);
            var decoder = ddsz.cdr.Decoder.initWithVersion(
                payload[ddsz.cdr.ENCAPSULATION_SIZE..],
                header.representation.endian(),
                header.representation.version(),
            );
            return try ddsz.cdr.decodeAlloc(&decoder, T, self.allocator);
        }

        pub fn deinit(self: *Self) void {
            self.encoding_buffer.deinit(self.allocator);
            self.raw.deinit();
            self.* = undefined;
        }
    };
}
