//! Unified communication middleware.
//!
//! `Middleware` selects one backend and exposes a common raw/typed topic API:
//!
//! * `local` — shared-memory IPC topics from `packages/ipc` (optionally opened
//!   through the daemonless filesystem registry for cross-process peers)
//! * `dds` — `packages/ddsz` DDS participants
//! * `ros2` — `packages/ros2-client` nodes, using ROS 2 topic names/types
//!
//! Typed topics serialize with the ddsz CDR codec, so the same `T` works with
//! every backend.
const std = @import("std");
const api = @import("middleware/api.zig");
pub const BackendKind = api.BackendKind;
pub const EndpointRole = api.EndpointRole;
pub const Options = api.Options;
pub const LocalIpcOptions = api.LocalIpcOptions;
pub const TopicSpec = api.TopicSpec;
pub const Received = api.Received;
pub const RawTopic = api.RawTopic;
pub const Loan = api.Loan;
pub const ReceivedView = api.ReceivedView;
pub const TypedTopic = @import("middleware/typed.zig").TypedTopic;
const LocalBackend = @import("middleware/backend/local.zig").Backend;
const DdsBackend = @import("middleware/backend/dds.zig").Backend;
const Ros2Backend = @import("middleware/backend/ros2.zig").Backend;

pub const Middleware = struct {
    allocator: std.mem.Allocator,
    options: Options,
    backend: union(BackendKind) {
        local: LocalBackend,
        dds: DdsBackend,
        ros2: Ros2Backend,
    },

    pub fn init(allocator: std.mem.Allocator, options: Options) !Middleware {
        return switch (options.backend) {
            .local => .{
                .allocator = allocator,
                .options = options,
                .backend = .{ .local = try LocalBackend.init(allocator, options) },
            },
            .dds => .{
                .allocator = allocator,
                .options = options,
                .backend = .{ .dds = try DdsBackend.init(allocator, options) },
            },
            .ros2 => .{
                .allocator = allocator,
                .options = options,
                .backend = .{ .ros2 = try Ros2Backend.init(allocator, options) },
            },
        };
    }

    pub fn deinit(self: *Middleware) void {
        switch (self.backend) {
            .local => |*backend| backend.deinit(),
            .dds => |*backend| backend.deinit(),
            .ros2 => |*backend| backend.deinit(),
        }
        self.* = undefined;
    }

    /// Advance backend discovery/timers or refresh broker registrations.
    pub fn step(self: *Middleware, timeout_ms: i32) !void {
        switch (self.backend) {
            .local => |*backend| backend.heartbeat(),
            .dds => |*backend| try backend.step(timeout_ms),
            .ros2 => |*backend| try backend.context.step(timeout_ms),
        }
    }

    pub fn createRawTopic(self: *Middleware, spec: TopicSpec) !RawTopic {
        try spec.qos.validate();
        return switch (self.backend) {
            .local => |*backend| backend.createRawTopic(self.allocator, spec),
            .dds => |*backend| backend.createRawTopic(self.allocator, spec),
            .ros2 => |*backend| backend.createRawTopic(self.allocator, spec),
        };
    }

    pub fn createRawPublisher(self: *Middleware, spec: TopicSpec) !RawTopic {
        var publisher = spec;
        publisher.role = .publisher;
        return self.createRawTopic(publisher);
    }

    pub fn createRawSubscriber(self: *Middleware, spec: TopicSpec) !RawTopic {
        var subscriber = spec;
        subscriber.role = .subscriber;
        return self.createRawTopic(subscriber);
    }

    pub fn createTypedTopic(self: *Middleware, comptime T: type, spec: TopicSpec) !TypedTopic(T) {
        return .{
            .allocator = self.allocator,
            .raw = try self.createRawTopic(spec),
        };
    }
};
