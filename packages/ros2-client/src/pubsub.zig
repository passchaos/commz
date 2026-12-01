//! Typed ROS 2 publishers and subscriptions over ddsz.
const std = @import("std");
const ddsz = @import("ddsz");
const graph = @import("graph.zig");
const message_info = @import("message_info.zig");
const qos = @import("qos.zig");

/// A typed publisher. `T` is the message struct and `type_name` is its ROS 2
/// DDS type name (for example `std_msgs::msg::dds_::String_`).
pub fn Publisher(comptime T: type, comptime type_name: []const u8) type {
    return struct {
        const Self = @This();

        writer: ddsz.TypedWriter(T),
        /// Local graph registry, when created through a node.
        registry: ?*graph.LocalRegistry = null,
        /// Owned DDS topic name used to remove the registry entry on deinit.
        topic_name: []u8 = &.{},

        pub fn init(participant: *ddsz.Participant, dds_topic: []const u8, profile: qos.QosProfile) !Self {
            const writer = try ddsz.TypedWriter(T).init(participant, dds_topic, type_name, .{
                .qos = profile.toWriterQos(),
            });
            return .{ .writer = writer };
        }

        /// Create a publisher and record it in the local graph registry.
        pub fn initRegistered(
            participant: *ddsz.Participant,
            dds_topic: []const u8,
            profile: qos.QosProfile,
            local_graph: *graph.LocalRegistry,
        ) !Self {
            var self = try init(participant, dds_topic, profile);
            errdefer self.writer.deinit();
            const name = try participant.gpa.dupe(u8, dds_topic);
            errdefer participant.gpa.free(name);
            try local_graph.addEndpoint(name, type_name, .publisher);
            self.registry = local_graph;
            self.topic_name = name;
            return self;
        }

        pub fn deinit(self: *Self) void {
            if (self.registry) |local_graph| {
                local_graph.removeEndpoint(self.topic_name, .publisher);
                self.writer.participant.gpa.free(self.topic_name);
            }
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

/// A decoded sample together with its DDS metadata.
pub fn Sample(comptime T: type) type {
    return struct {
        value: T,
        info: message_info.MessageInfo,

        /// Release variable-length fields owned by `value`.
        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            ddsz.cdr.freeDecoded(T, &self.value, allocator);
            self.* = undefined;
        }
    };
}

/// A typed subscription.
pub fn Subscription(comptime T: type, comptime type_name: []const u8) type {
    return struct {
        const Self = @This();

        reader: ddsz.TypedReader(T),
        /// Local graph registry, when created through a node.
        registry: ?*graph.LocalRegistry = null,
        /// Owned DDS topic name used to remove the registry entry on deinit.
        topic_name: []u8 = &.{},

        pub fn init(participant: *ddsz.Participant, dds_topic: []const u8, profile: qos.QosProfile) !Self {
            const reader = try ddsz.TypedReader(T).init(participant, dds_topic, type_name, .{
                .qos = profile.toReaderQos(),
            });
            return .{ .reader = reader };
        }

        /// Create a subscription and record it in the local graph registry.
        pub fn initRegistered(
            participant: *ddsz.Participant,
            dds_topic: []const u8,
            profile: qos.QosProfile,
            local_graph: *graph.LocalRegistry,
        ) !Self {
            var self = try init(participant, dds_topic, profile);
            errdefer self.reader.deinit();
            const name = try participant.gpa.dupe(u8, dds_topic);
            errdefer participant.gpa.free(name);
            try local_graph.addEndpoint(name, type_name, .subscription);
            self.registry = local_graph;
            self.topic_name = name;
            return self;
        }

        pub fn deinit(self: *Self) void {
            if (self.registry) |local_graph| {
                local_graph.removeEndpoint(self.topic_name, .subscription);
                self.reader.participant.gpa.free(self.topic_name);
            }
            self.reader.deinit();
            self.* = undefined;
        }

        /// Take one sample into caller-owned storage. Types with variable
        /// length fields should use `takeAlloc` instead.
        pub fn take(self: *Self, value: *T) !bool {
            return self.reader.take(value);
        }

        /// Take one sample and return its source timestamp, sequence number
        /// and publisher GID.
        pub fn takeWithInfo(self: *Self, value: *T) !?message_info.MessageInfo {
            const info = try self.reader.takeSample(value) orelse return null;
            return message_info.MessageInfo.fromSampleInfo(info);
        }

        /// Take one sample and allocate its variable-length fields. Release
        /// with `ddsz.cdr.freeDecoded(T, &value, allocator)`.
        pub fn takeAlloc(self: *Self, allocator: std.mem.Allocator) !?T {
            return self.reader.takeAlloc(allocator);
        }

        /// Like `takeAlloc`, but also returns the sample metadata. Release
        /// with `sample.deinit(allocator)`.
        pub fn takeAllocWithInfo(self: *Self, allocator: std.mem.Allocator) !?Sample(T) {
            const sample = self.reader.local.take(self.reader.participant.gpa) orelse return null;
            defer self.reader.participant.gpa.free(sample.payload);
            const header = try ddsz.cdr.parseEncapsulation(sample.payload);
            var decoder = ddsz.cdr.Decoder.initWithVersion(
                sample.payload[ddsz.cdr.ENCAPSULATION_SIZE..],
                header.representation.endian(),
                header.representation.version(),
            );
            decoder.collection_profile = self.reader.local.collection_profile;
            const value = try ddsz.cdr.decodeAlloc(&decoder, T, allocator);
            return .{
                .value = value,
                .info = message_info.MessageInfo.fromSampleInfo(sample.info()),
            };
        }

        pub fn matchedPublishers(self: *Self) usize {
            return self.reader.matchedCount();
        }
    };
}
