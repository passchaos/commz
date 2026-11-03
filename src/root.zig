//! commz: Project-Z unified communication layer.
//!
//! Current implementation status is tracked in `status.zig`. The first
//! milestone covers local shared-memory IPC: a versioned ABI, memfd segments,
//! a bounded block arena, a lock-free ring, loan/publish/take/release, and a
//! Unix-domain control plane with `SCM_RIGHTS` fd passing.
//!
//! Local RPC (`commz.rpc`) provides request/reply, streaming, cancel, deadline
//! and capability checks over IPC topics, with raw/Cap'n Proto/FlatBuffers
//! payload validation. Cross-machine transport, generated cpz RPC dispatch,
//! ROS2/Zenoh adapters, recording and device memory adapters are still
//! incomplete or scaffolded.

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

    pub const Server = control.Server;
    pub const Connection = control.Connection;
    pub const Offer = control.Offer;
    pub const ControlMessage = control.ControlMessage;
};

pub const discovery = struct {
    pub const registry = @import("discovery/registry.zig");
    pub const broker = @import("discovery/broker.zig");
    pub const mdns = @import("discovery/mdns.zig");
    pub const ssdp = @import("discovery/ssdp.zig");
    pub const gossip = @import("discovery/gossip.zig");
    pub const persist = @import("discovery/persist.zig");
    pub const Registry = registry.Registry;
    pub const Broker = broker.Broker;
    pub const BrokerClient = broker.Client;
};

pub const rpc = @import("rpc/root.zig");
pub const transport = @import("transport/root.zig");
pub const tcp = transport.tcp;
pub const device = @import("device/root.zig");
pub const ros = @import("ros/root.zig");
pub const zenoh = @import("zenoh/root.zig");
pub const record = @import("record/root.zig");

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
    _ = discovery.registry;
    _ = discovery.broker;
    _ = discovery.mdns;
    _ = discovery.ssdp;
    _ = discovery.gossip;
    _ = discovery.persist;
    _ = rpc;
    _ = transport;
    _ = device;
    _ = ros;
    _ = zenoh;
    _ = record;
}

test {
    std.testing.refAllDecls(@This());
}
