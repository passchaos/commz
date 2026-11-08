//! commz: Project-Z single-host communication layer.
//!
//! Current implementation status is tracked in `status.zig`. The mainline
//! covers local shared-memory IPC: a versioned ABI, memfd segments, a bounded
//! block arena, a lock-free ring, loan/publish/take/release, and a Unix-domain
//! control plane with `SCM_RIGHTS` fd passing.
//!
//! `commz.rpc` is a minimal local request/reply layer over IPC topics with
//! deadline handling and raw/Cap'n Proto/FlatBuffers payload validation.
//! `commz.discovery` keeps the local registry and UDS broker; `commz.device`
//! keeps DMA-BUF, CUDA IPC, topology and NVML.
//!
//! Cross-machine transport, gRPC, ROS2, Zenoh, MCAP and the multi-node device
//! adapters are deferred: their source stays in the tree but they are not
//! exported or built by default.

const std = @import("std");

pub const abi = @import("abi.zig");
pub const status = @import("status.zig");
pub const platform = @import("platform.zig");

pub const core = struct {
    pub const qos = @import("core/qos.zig");
    pub const types = @import("core/types.zig");
    pub const endpoint = @import("core/endpoint.zig");
    pub const participant = @import("core/participant.zig");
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

pub const discovery = struct {
    pub const registry = @import("discovery/registry.zig");
    pub const broker = @import("discovery/broker.zig");
    pub const persist = @import("discovery/persist.zig");
    pub const fs_registry = @import("discovery/fs_registry.zig");
    pub const Registry = registry.Registry;
    pub const Broker = broker.Broker;
    pub const BrokerClient = broker.Client;
};

pub const rpc = @import("rpc/root.zig");
pub const device = @import("device/root.zig");

pub const Qos = core.qos.Qos;
pub const Participant = core.participant.Participant;
pub const Registry = discovery.Registry;

comptime {
    _ = abi;
    _ = status;
    _ = platform;
    _ = core.qos;
    _ = core.types;
    _ = core.endpoint;
    _ = core.participant;
    _ = core.service;
    _ = shm.segment;
    _ = shm.allocator;
    _ = shm.ring;
    _ = shm.topic;
    _ = ipc.control;
    _ = ipc.wakeup;
    _ = ipc.event;
    _ = discovery.registry;
    _ = discovery.broker;
    _ = discovery.persist;
    _ = discovery.fs_registry;
    _ = rpc;
    _ = device;
}

test {
    std.testing.refAllDecls(@This());
}
