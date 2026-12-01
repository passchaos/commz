//! Synthetic device topology model for placement and transport selection.
//!
//! This mirrors forge's `DeviceLinkKind` vocabulary (PCIe/NVLink/XGMI/CXL/
//! network) without owning transfer APIs. It is a validated in-memory model;
//! hardware probing belongs in a separate adapter.

const std = @import("std");
const types = @import("types.zig");

pub const DeviceId = u32;

pub const Link = struct {
    from: DeviceId,
    to: DeviceId,
    kind: types.DeviceLinkKind,
    bandwidth_gbps: u32 = 0,
    latency_ns: u32 = 0,
};

pub const Device = struct {
    id: DeviceId,
    name: []u8,
    domains: u8,

    pub fn supports(self: Device, domain: types.MemoryDomain) bool {
        return self.domains & domainBit(domain) != 0;
    }
};

pub const Error = error{
    DuplicateDevice,
    DeviceNotFound,
    InvalidLink,
    DuplicateLink,
    OutOfMemory,
};

pub const Topology = struct {
    allocator: std.mem.Allocator,
    devices: std.ArrayList(Device) = .empty,
    links: std.ArrayList(Link) = .empty,

    pub fn init(allocator: std.mem.Allocator) Topology {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Topology) void {
        for (self.devices.items) |device| self.allocator.free(device.name);
        self.devices.deinit(self.allocator);
        self.links.deinit(self.allocator);
    }

    pub fn addDevice(self: *Topology, id: DeviceId, name: []const u8, domains: []const types.MemoryDomain) Error!void {
        if (name.len == 0 or name.len > 128) return error.InvalidLink;
        if (self.findDevice(id) != null) return error.DuplicateDevice;
        var mask: u8 = 0;
        for (domains) |domain| mask |= domainBit(domain);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        try self.devices.append(self.allocator, .{ .id = id, .name = owned_name, .domains = mask });
    }

    pub fn addLink(self: *Topology, link: Link) Error!void {
        if (link.from == link.to) return error.InvalidLink;
        if (self.findDevice(link.from) == null or self.findDevice(link.to) == null) return error.DeviceNotFound;
        for (self.links.items) |existing| {
            if (existing.from == link.from and existing.to == link.to and existing.kind == link.kind) {
                return error.DuplicateLink;
            }
        }
        try self.links.append(self.allocator, link);
    }

    pub fn findDevice(self: *const Topology, id: DeviceId) ?Device {
        for (self.devices.items) |device| {
            if (device.id == id) return device;
        }
        return null;
    }

    pub fn directLink(self: *const Topology, from: DeviceId, to: DeviceId) ?Link {
        for (self.links.items) |link| {
            if (link.from == from and link.to == to) return link;
        }
        return null;
    }

    /// Breadth-first reachability over directed links.
    pub fn hasPath(self: *const Topology, from: DeviceId, to: DeviceId) bool {
        if (self.findDevice(from) == null or self.findDevice(to) == null) return false;
        if (from == to) return true;
        var visited = [_]bool{false} ** 64;
        var queue: [64]DeviceId = undefined;
        var head: usize = 0;
        var tail: usize = 0;
        queue[tail] = from;
        tail += 1;
        visited[from % 64] = true;
        while (head < tail) {
            const current = queue[head];
            head += 1;
            for (self.links.items) |link| {
                if (link.from != current) continue;
                if (link.to == to) return true;
                const index = link.to % 64;
                if (visited[index]) continue;
                visited[index] = true;
                if (tail >= queue.len) return false;
                queue[tail] = link.to;
                tail += 1;
            }
        }
        return false;
    }

    pub fn validate(self: *const Topology) Error!void {
        for (self.devices.items, 0..) |device, index| {
            for (self.devices.items[index + 1 ..]) |other| {
                if (other.id == device.id) return error.DuplicateDevice;
            }
        }
        for (self.links.items) |link| {
            if (link.from == link.to) return error.InvalidLink;
            if (self.findDevice(link.from) == null or self.findDevice(link.to) == null) return error.DeviceNotFound;
        }
    }
};

fn domainBit(domain: types.MemoryDomain) u8 {
    return switch (domain) {
        .host => 1 << 0,
        .shm => 1 << 1,
        .device => 1 << 2,
        .remote => 1 << 3,
    };
}

test "topology: host + two GPUs with PCIe and NVLink" {
    var topology = Topology.init(std.testing.allocator);
    defer topology.deinit();

    try topology.addDevice(0, "host", &.{ .host, .shm });
    try topology.addDevice(1, "gpu0", &.{.device});
    try topology.addDevice(2, "gpu1", &.{.device});
    try topology.addLink(.{ .from = 0, .to = 1, .kind = .pcie, .bandwidth_gbps = 64 });
    try topology.addLink(.{ .from = 0, .to = 2, .kind = .pcie, .bandwidth_gbps = 64 });
    try topology.addLink(.{ .from = 1, .to = 2, .kind = .nvlink, .bandwidth_gbps = 600, .latency_ns = 500 });
    try topology.validate();

    try std.testing.expectEqual(types.DeviceLinkKind.pcie, topology.directLink(0, 1).?.kind);
    try std.testing.expectEqual(types.DeviceLinkKind.nvlink, topology.directLink(1, 2).?.kind);
    try std.testing.expect(topology.hasPath(0, 2));
    try std.testing.expect(topology.hasPath(1, 2));
    try std.testing.expect(topology.findDevice(0).?.supports(.host));
    try std.testing.expect(!topology.findDevice(1).?.supports(.shm));
    try std.testing.expectEqual(@as(?Link, null), topology.directLink(2, 0));
}

test "topology: duplicate devices/links and unknown endpoints are rejected" {
    var topology = Topology.init(std.testing.allocator);
    defer topology.deinit();
    try topology.addDevice(0, "host", &.{.host});
    try topology.addDevice(1, "gpu", &.{.device});
    try std.testing.expectError(error.DuplicateDevice, topology.addDevice(0, "host2", &.{.host}));
    try std.testing.expectError(error.DeviceNotFound, topology.addLink(.{ .from = 0, .to = 9, .kind = .pcie }));
    try std.testing.expectError(error.InvalidLink, topology.addLink(.{ .from = 1, .to = 1, .kind = .nvlink }));
    try topology.addLink(.{ .from = 0, .to = 1, .kind = .pcie });
    try std.testing.expectError(error.DuplicateLink, topology.addLink(.{ .from = 0, .to = 1, .kind = .pcie }));
}
