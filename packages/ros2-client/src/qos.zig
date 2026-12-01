//! ROS 2 QoS profiles mapped onto ddsz QoS policies.
//!
//! The profile mirrors the Rust `ros2-client` `QosProfile`: reliability,
//! durability, history, deadline, lifespan, liveliness and lease. `null`
//! durations mean infinite, matching the ROS 2 defaults.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;

pub const ReliabilityKind = enum { best_effort, reliable };
pub const Durability = enum { volatile_, transient_local };
pub const HistoryKind = enum { keep_last, keep_all };
pub const LivelinessKind = enum { automatic, manual_by_participant };

pub const Reliability = struct {
    kind: ReliabilityKind = .best_effort,
    /// How long a reliable write may wait for send-window space.
    max_blocking_ns: u64 = 100 * std.time.ns_per_ms,
};

pub const History = struct {
    kind: HistoryKind = .keep_last,
    depth: u32 = 1,
};

pub const QosProfile = struct {
    reliability: Reliability = .{},
    durability: Durability = .volatile_,
    history: History = .{},
    deadline_ns: ?u64 = null,
    lifespan_ns: ?u64 = null,
    liveliness: LivelinessKind = .automatic,
    liveliness_lease_ns: ?u64 = null,

    pub fn toWriterQos(self: QosProfile) ddsz.dds.qos.WriterQos {
        return .{
            .reliability = .{
                .kind = if (self.reliability.kind == .reliable) .reliable else .best_effort,
                .max_blocking_time = types.Duration.fromNanos(@intCast(self.reliability.max_blocking_ns)),
            },
            .durability = .{
                .kind = if (self.durability == .transient_local) .transient_local else .volatile_,
            },
            .history = .{
                .kind = if (self.history.kind == .keep_all) .keep_all else .keep_last,
                .depth = @intCast(self.history.depth),
            },
            .deadline = durationOrInfinite(self.deadline_ns),
            .lifespan = durationOrInfinite(self.lifespan_ns),
            .liveliness = .{
                .kind = if (self.liveliness == .manual_by_participant) .manual_by_participant else .automatic,
                .lease_duration = durationOrInfinite(self.liveliness_lease_ns),
            },
        };
    }

    pub fn toReaderQos(self: QosProfile) ddsz.dds.qos.ReaderQos {
        return .{
            .reliability = .{
                .kind = if (self.reliability.kind == .reliable) .reliable else .best_effort,
                .max_blocking_time = types.Duration.fromNanos(@intCast(self.reliability.max_blocking_ns)),
            },
            .durability = .{
                .kind = if (self.durability == .transient_local) .transient_local else .volatile_,
            },
            .history = .{
                .kind = if (self.history.kind == .keep_all) .keep_all else .keep_last,
                .depth = @intCast(self.history.depth),
            },
            .deadline = durationOrInfinite(self.deadline_ns),
            .liveliness = .{
                .kind = if (self.liveliness == .manual_by_participant) .manual_by_participant else .automatic,
                .lease_duration = durationOrInfinite(self.liveliness_lease_ns),
            },
        };
    }

    pub fn withDepth(self: QosProfile, depth: u32) QosProfile {
        var profile = self;
        profile.history = .{ .kind = .keep_last, .depth = depth };
        return profile;
    }

    pub fn reliable(self: QosProfile) QosProfile {
        var profile = self;
        profile.reliability = .{ .kind = .reliable };
        return profile;
    }

    pub fn bestEffort(self: QosProfile) QosProfile {
        var profile = self;
        profile.reliability = .{ .kind = .best_effort };
        return profile;
    }
};

fn durationOrInfinite(ns: ?u64) types.Duration {
    if (ns) |value| return types.Duration.fromNanos(@intCast(value));
    return types.Duration.infinite;
}

/// ROS 2 subscription default: best-effort, volatile, keep-last 1.
pub const subscription_default: QosProfile = .{};

/// ROS 2 publisher default: reliable, volatile, keep-last 1.
pub const publisher_default: QosProfile = .{ .reliability = .{ .kind = .reliable } };

/// ROS 2 sensor-data profile: best-effort, keep-last 5.
pub const sensor_data: QosProfile = .{
    .reliability = .{ .kind = .best_effort },
    .history = .{ .kind = .keep_last, .depth = 5 },
};

/// ROS 2 service profile: reliable, volatile, keep-last 10.
pub const services: QosProfile = .{
    .reliability = .{ .kind = .reliable },
    .history = .{ .kind = .keep_last, .depth = 10 },
};

/// `/rosout`: reliable with a deep history.
pub const rosout: QosProfile = .{
    .reliability = .{ .kind = .reliable },
    .history = .{ .kind = .keep_last, .depth = 1000 },
};

/// `/parameter_events`: reliable transient-local, keep-last 1.
pub const parameter_events: QosProfile = .{
    .reliability = .{ .kind = .reliable },
    .durability = .transient_local,
    .history = .{ .kind = .keep_last, .depth = 1 },
};

/// ROS 2 action status topics: reliable transient-local, keep-last 1.
pub const action_status: QosProfile = parameter_events;

/// `ros_discovery_info` writer: reliable transient-local, keep-last 1.
pub const ros_discovery_writer: QosProfile = parameter_events;

/// `ros_discovery_info` reader: transient-local so late joiners receive the
/// current node/entity table.
pub const ros_discovery_reader: QosProfile = parameter_events;

test "profiles map onto ddsz QoS" {
    const writer = subscription_default.toWriterQos();
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.best_effort, writer.reliability.kind);
    try std.testing.expectEqual(@as(i32, 1), writer.history.depth);
    try std.testing.expect(writer.deadline.isInfinite());

    const reader = publisher_default.toReaderQos();
    try std.testing.expectEqual(ddsz.dds.qos.ReliabilityKind.reliable, reader.reliability.kind);

    const latched = QosProfile{
        .durability = .transient_local,
        .history = .{ .kind = .keep_last, .depth = 10 },
        .deadline_ns = 5 * std.time.ns_per_s,
    };
    const latched_reader = latched.toReaderQos();
    try std.testing.expectEqual(ddsz.dds.qos.DurabilityKind.transient_local, latched_reader.durability.kind);
    try std.testing.expectEqual(@as(i64, 5 * std.time.ns_per_s), latched_reader.deadline.toNanos());
}
