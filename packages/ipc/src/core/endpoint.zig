//! Endpoint descriptors. An endpoint is a logical handle owned by a
//! participant; for the IPC milestone it borrows a topic pointer owned by the
//! participant.

const std = @import("std");
const types = @import("types.zig");
const qos_mod = @import("qos.zig");

pub const Endpoint = struct {
    id: types.EndpointId,
    kind: types.EndpointKind,
    name: []const u8,
    qos: qos_mod.Qos,
    topic: ?*anyopaque = null,

    pub fn isReader(self: Endpoint) bool {
        return switch (self.kind) {
            .subscriber, .service_client, .action_client => true,
            else => false,
        };
    }

    pub fn isWriter(self: Endpoint) bool {
        return switch (self.kind) {
            .publisher, .service_server, .action_server => true,
            else => false,
        };
    }
};

test "endpoint: reader/writer classification" {
    const reader = Endpoint{ .id = 1, .kind = .subscriber, .name = "in", .qos = .{} };
    const writer = Endpoint{ .id = 2, .kind = .publisher, .name = "out", .qos = .{} };
    try std.testing.expect(reader.isReader());
    try std.testing.expect(!reader.isWriter());
    try std.testing.expect(writer.isWriter());
    try std.testing.expect(!writer.isReader());
}
