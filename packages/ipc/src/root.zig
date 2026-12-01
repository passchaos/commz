//! Generic single-host IPC primitives: shared-memory segments, block arenas,
//! lock-free rings, topics with loan/publish/take/release, UDS control with
//! `SCM_RIGHTS`, event/wakeup adapters, and shared QoS/type descriptors.
const std = @import("std");

pub const abi = @import("abi.zig");
pub const platform = @import("platform.zig");

pub const core = struct {
    pub const qos = @import("core/qos.zig");
    pub const types = @import("core/types.zig");
    pub const endpoint = @import("core/endpoint.zig");
    pub const service = @import("core/service.zig");
};

pub const shm = struct {
    pub const segment = @import("shm/segment.zig");
    pub const allocator = @import("shm/allocator.zig");
    pub const ring = @import("shm/ring.zig");
    pub const topic = @import("shm/topic.zig");

    pub const Segment = segment.Segment;
    pub const Arena = allocator.Arena;
    pub const Ring = ring.Ring;
    pub const Topic = topic.Topic;
    pub const Publisher = topic.Publisher;
    pub const Subscriber = topic.Subscriber;
    pub const Loan = topic.Loan;
    pub const Received = topic.Received;
    pub const PublishResult = topic.PublishResult;
};

pub const ipc = struct {
    pub const control = @import("ipc/control.zig");
    pub const wakeup = @import("ipc/wakeup.zig");
    pub const event = @import("ipc/event.zig");

    pub const Server = control.Server;
    pub const Connection = control.Connection;
    pub const Offer = control.Offer;
    pub const ControlMessage = control.ControlMessage;
    pub const EventFd = wakeup.EventFd;
    pub const Event = event.Event;
    pub const Notifier = event.Notifier;
    pub const Listener = event.Listener;
    pub const WaitSet = event.WaitSet;
};

pub const Qos = core.qos.Qos;

test {
    std.testing.refAllDecls(@This());
}
