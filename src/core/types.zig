//! Shared endpoint/topic/service identifier types.
//!
//! Identifiers are explicit integers, never pointers, so they can be written to
//! shared memory and control records without platform-dependent layout.

const std = @import("std");

pub const ParticipantId = u32;
pub const EndpointId = u64;
pub const TopicId = u32;
pub const ServiceId = u32;
pub const SegmentId = u32;
pub const Generation = u32;

pub const EndpointKind = enum(u8) {
    publisher,
    subscriber,
    service_client,
    service_server,
    action_client,
    action_server,
};

pub const Payload = struct {
    bytes: []const u8,
    kind: u32 = 0,
    timestamp_ns: u64 = 0,
};

pub const Limits = struct {
    pub const max_name_len: usize = 64;
    /// Topic names must fit the shared-memory/control-record name field.
    pub const max_topic_name_len: usize = 64;
    pub const max_endpoints_per_participant: usize = 4096;
    pub const max_segments_per_participant: usize = 256;
};

pub fn validName(name: []const u8, max_len: usize) bool {
    if (name.len == 0 or name.len > max_len) return false;
    for (name) |byte| {
        switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '/', ':', '@' => {},
            else => return false,
        }
    }
    return true;
}

test "types: names are bounded and character-restricted" {
    try std.testing.expect(validName("camera/front", Limits.max_topic_name_len));
    try std.testing.expect(!validName("", Limits.max_topic_name_len));
    try std.testing.expect(!validName("bad name", Limits.max_topic_name_len));
    try std.testing.expect(!validName("x" ** 65, Limits.max_topic_name_len));
    try std.testing.expect(!validName("x" ** 129, Limits.max_topic_name_len));
}
