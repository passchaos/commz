//! commz: unified single-host communication middleware.
//!
//! The implementation is split into packages:
//!
//! * `packages/ipc` — shared-memory topics, UDS control, fd passing, wakeups,
//!   QoS/types/service descriptors.
//! * `packages/discovery` — local registry, UDS broker and filesystem registry.
//! * `packages/device` — DMA-BUF, CUDA IPC, topology and NVML.
//! * `packages/ddsz` — DDS/RTPS.
//! * `packages/ros2-client` — ROS 2 client and `.msg` code generation.
//!
//! `Middleware` selects a backend (`local`, `dds`, `ros2`) and exposes the same
//! raw/typed topic API over each. `local`/`rpc` retain the original IPC
//! participant and local request/reply layer built on those packages.
const std = @import("std");

pub const ipc_pkg = @import("ipc");
pub const ipc = ipc_pkg.ipc;
pub const discovery = @import("discovery");
pub const device = @import("device");
pub const dds = @import("ddsz");
pub const ros2 = @import("ros2_client");
pub const middleware = @import("middleware.zig");
pub const status = @import("status.zig");
pub const rpc = @import("rpc/root.zig");

pub const abi = ipc_pkg.abi;
pub const platform = ipc_pkg.platform;
pub const core = ipc_pkg.core;
pub const shm = ipc_pkg.shm;

pub const local = struct {
    pub const Participant = @import("local/participant.zig").Participant;
    pub const Options = @import("local/participant.zig").Options;
    pub const Error = @import("local/participant.zig").Error;
};

pub const Qos = ipc_pkg.core.qos.Qos;
pub const Participant = local.Participant;
pub const Registry = discovery.Registry;
pub const Middleware = middleware.Middleware;
pub const BackendKind = middleware.BackendKind;
pub const TopicSpec = middleware.TopicSpec;

comptime {
    _ = ipc_pkg;
    _ = discovery;
    _ = device;
    _ = dds;
    _ = ros2;
    _ = middleware;
    _ = rpc;
}

test {
    std.testing.refAllDecls(@This());
}
