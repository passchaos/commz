//! Metadata attached to received samples: source timestamp, sequence number,
//! publisher GID and RPC correlation, modeled on the Rust `ros2-client`
//! `MessageInfo`.
const std = @import("std");
const ddsz = @import("ddsz");
const time = @import("time.zig");

const types = ddsz.rtps.types;

/// A DDS global identifier (16 bytes: 12-byte prefix plus entity id).
pub const Gid = struct {
    bytes: [16]u8 = [_]u8{0} ** 16,

    pub fn fromGuid(guid: types.Guid) Gid {
        return .{ .bytes = guid.toBytes() };
    }

    pub fn toGuid(self: Gid) types.Guid {
        return types.Guid.fromBytes(self.bytes);
    }

    pub fn eql(a: Gid, b: Gid) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn format(self: Gid, comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
        for (self.bytes) |byte| try writer.print("{x:0>2}", .{byte});
    }
};

/// Identifies a service request (client GID plus sequence number). This is the
/// same type ddsz uses for RPC correlation, so a `MessageInfo` can carry a
/// request id without conversion.
pub const RequestId = ddsz.dds.rpc.RequestId;
pub const RmwRequestId = RequestId;

/// Convert an RTPS timestamp (seconds plus 1/2^32 fraction) into ROS time.
pub fn timeFromTimestamp(timestamp: types.Timestamp) time.Time {
    const nanos: u64 = (@as(u64, timestamp.fraction) * std.time.ns_per_s) >> 32;
    return .{ .sec = timestamp.seconds, .nanosec = @intCast(nanos) };
}

pub const MessageInfo = struct {
    /// Local reception time, when the backend records it. ddsz's public
    /// SampleInfo does not, so this is normally `null`.
    received_timestamp: ?time.Time = null,
    /// Source timestamp set by the publisher.
    source_timestamp: ?time.Time = null,
    /// Per-publisher sequence number.
    sequence_number: i64 = 0,
    /// GID of the publishing entity.
    publisher_gid: Gid = .{},
    /// Identity of the request this sample replies to, for services.
    related_request_id: ?RequestId = null,

    pub fn fromSampleInfo(info: ddsz.dds.participant.SampleInfo) MessageInfo {
        return .{
            .source_timestamp = timeFromTimestamp(info.timestamp),
            .sequence_number = info.sample_identity.sequence_number.toI64(),
            .publisher_gid = Gid.fromGuid(info.writer_guid),
            .related_request_id = if (info.related_sample_identity.isUnknown())
                null
            else
                RequestId{ .identity = info.related_sample_identity },
        };
    }
};

test "RTPS timestamps convert to ROS time" {
    const timestamp: types.Timestamp = .{
        .seconds = 1_700_000_000,
        .fraction = @intCast((@as(u64, 500_000_000) << 32) / std.time.ns_per_s),
    };
    const converted = timeFromTimestamp(timestamp);
    try std.testing.expectEqual(@as(i32, 1_700_000_000), converted.sec);
    try std.testing.expectEqual(@as(u32, 500_000_000), converted.nanosec);
}

test "message info maps sample identity fields" {
    const guid = types.Guid.fromBytes(.{
        1, 2,  3,  4,  5,  6,  7,  8,
        9, 10, 11, 12, 13, 14, 15, 16,
    });
    var info = ddsz.dds.participant.SampleInfo{};
    info.writer_guid = guid;
    info.sample_identity = .{
        .writer_guid = guid,
        .sequence_number = types.SequenceNumber.fromI64(42),
    };
    info.timestamp = .{ .seconds = 10, .fraction = 0 };
    const mapped = MessageInfo.fromSampleInfo(info);
    try std.testing.expectEqual(@as(i64, 42), mapped.sequence_number);
    try std.testing.expect(mapped.publisher_gid.eql(.{ .bytes = guid.toBytes() }));
    try std.testing.expectEqual(@as(i32, 10), mapped.source_timestamp.?.sec);
    try std.testing.expect(mapped.related_request_id == null);
}
