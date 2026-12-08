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
            self.encoding_buffer.clearRetainingCapacity();
            const buffer = &self.encoding_buffer;
            _ = try ddsz.cdr.beginEncapsulated(self.allocator, buffer, .cdr_le);
            var encoder = ddsz.cdr.Encoder.init(self.allocator, buffer, .little);
            try encoder.write(value);
            try self.raw.publish(buffer.items);
        }

        pub fn take(self: *Self) !?T {
            const sample = (try self.raw.take(self.allocator)) orelse return null;
            defer self.allocator.free(sample.payload);
            const header = try ddsz.cdr.parseEncapsulation(sample.payload);
            var decoder = ddsz.cdr.Decoder.initWithVersion(
                sample.payload[ddsz.cdr.ENCAPSULATION_SIZE..],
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
