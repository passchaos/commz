//! Local service discovery: registry, UDS broker, metadata persistence and
//! the daemonless filesystem registry. Network discovery (mDNS/SSDP/gossip)
//! remains deferred and is not exported.
const std = @import("std");

pub const registry = @import("registry.zig");
pub const broker = @import("broker.zig");
pub const persist = @import("persist.zig");
pub const fs_registry = @import("fs_registry.zig");

pub const Registry = registry.Registry;
pub const Broker = broker.Broker;
pub const BrokerClient = broker.Client;
pub const BrokerSession = broker.Session;

test {
    std.testing.refAllDecls(@This());
}
