//! Typed ROS 2 publishers and subscriptions over ddsz.
const std = @import("std");
const ddsz = @import("ddsz");
const qos = @import("qos.zig");

/// A typed publisher. `T` is the message struct and `type_name` is its ROS 2
/// DDS type name (for example `std_msgs::msg::dds_::String_`).
pub fn Publisher(comptime T: type, comptime type_name: []const u8) type {
    return struct {
        const Self = @This();

        writer: ddsz.TypedWriter(T),

        pub fn init(participant: *ddsz.Participant, dds_topic: []const u8, profile: qos.QosProfile) !Self {
            const writer = try ddsz.TypedWriter(T).init(participant, dds_topic, type_name, .{
                .qos = profile.toWriterQos(),
            });
            return .{ .writer = writer };
        }

        pub fn deinit(self: *Self) void {
            self.writer.deinit();
            self.* = undefined;
        }

        pub fn publish(self: *Self, value: T) !void {
            try self.writer.write(value);
        }

        pub fn matchedSubscriptions(self: *Self) usize {
            return self.writer.matchedCount();
        }
    };
}

/// A typed subscription.
pub fn Subscription(comptime T: type, comptime type_name: []const u8) type {
    return struct {
        const Self = @This();

        reader: ddsz.TypedReader(T),

        pub fn init(participant: *ddsz.Participant, dds_topic: []const u8, profile: qos.QosProfile) !Self {
            const reader = try ddsz.TypedReader(T).init(participant, dds_topic, type_name, .{
                .qos = profile.toReaderQos(),
            });
            return .{ .reader = reader };
        }

        pub fn deinit(self: *Self) void {
            self.reader.deinit();
            self.* = undefined;
        }

        /// Take one sample into caller-owned storage. Types with variable
        /// length fields should use `takeAlloc` instead.
        pub fn take(self: *Self, value: *T) !bool {
            return self.reader.take(value);
        }

        /// Take one sample and allocate its variable-length fields. Release
        /// with `ddsz.cdr.freeDecoded(T, &value, allocator)`.
        pub fn takeAlloc(self: *Self, allocator: std.mem.Allocator) !?T {
            return self.reader.takeAlloc(allocator);
        }

        pub fn matchedPublishers(self: *Self) usize {
            return self.reader.matchedCount();
        }
    };
}
