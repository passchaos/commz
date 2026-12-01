//! Lightweight NVML probe for GPU identity/PCI topology. Optional; absence is
//! reported as `error.RuntimeNotFound`.

const std = @import("std");

pub const Error = error{
    RuntimeNotFound,
    MissingSymbol,
    NvmlError,
    OutOfMemory,
};

pub const PciInfo = extern struct {
    bus_id: [32]u8,
    domain: u32,
    bus: u32,
    device: u32,
    pci_device_id: u32,
    pci_subsystem_id: u32,
    reserved0: u32,
    reserved1: u32,
    reserved2: u32,
    reserved3: u32,
};

pub const GpuInfo = struct {
    index: u32,
    name: []u8,
    bus_id: []u8,
    domain: u32,
    bus: u32,
    device: u32,

    pub fn deinit(self: *GpuInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.bus_id);
    }
};

pub const Adapter = struct {
    lib: std.DynLib,
    init_fn: *const fn () callconv(.c) c_int,
    shutdown_fn: *const fn () callconv(.c) c_int,
    count_fn: *const fn (*c_uint) callconv(.c) c_int,
    handle_fn: *const fn (c_uint, *?*anyopaque) callconv(.c) c_int,
    name_fn: *const fn (?*anyopaque, [*]u8, c_uint) callconv(.c) c_int,
    pci_fn: *const fn (?*anyopaque, *PciInfo) callconv(.c) c_int,

    pub fn init() Error!Adapter {
        var lib = std.DynLib.open("libnvidia-ml.so.1") catch return error.RuntimeNotFound;
        errdefer lib.close();
        const init_fn = lib.lookup(*const fn () callconv(.c) c_int, "nvmlInit_v2") orelse return error.MissingSymbol;
        const shutdown_fn = lib.lookup(*const fn () callconv(.c) c_int, "nvmlShutdown") orelse return error.MissingSymbol;
        const count_fn = lib.lookup(*const fn (*c_uint) callconv(.c) c_int, "nvmlDeviceGetCount_v2") orelse return error.MissingSymbol;
        const handle_fn = lib.lookup(*const fn (c_uint, *?*anyopaque) callconv(.c) c_int, "nvmlDeviceGetHandleByIndex_v2") orelse return error.MissingSymbol;
        const name_fn = lib.lookup(*const fn (?*anyopaque, [*]u8, c_uint) callconv(.c) c_int, "nvmlDeviceGetName") orelse return error.MissingSymbol;
        const pci_fn = lib.lookup(*const fn (?*anyopaque, *PciInfo) callconv(.c) c_int, "nvmlDeviceGetPciInfo_v3") orelse return error.MissingSymbol;
        return .{
            .lib = lib,
            .init_fn = init_fn,
            .shutdown_fn = shutdown_fn,
            .count_fn = count_fn,
            .handle_fn = handle_fn,
            .name_fn = name_fn,
            .pci_fn = pci_fn,
        };
    }

    pub fn deinit(self: *Adapter) void {
        self.lib.close();
    }

    pub fn runtimeInit(self: *Adapter) Error!void {
        if (self.init_fn() != 0) return error.NvmlError;
    }

    pub fn runtimeShutdown(self: *Adapter) void {
        _ = self.shutdown_fn();
    }

    pub fn deviceCount(self: *Adapter) Error!u32 {
        var count: c_uint = 0;
        if (self.count_fn(&count) != 0) return error.NvmlError;
        return @intCast(count);
    }

    pub fn probe(self: *Adapter, allocator: std.mem.Allocator) Error![]GpuInfo {
        const count = try self.deviceCount();
        const devices = try allocator.alloc(GpuInfo, count);
        var created: usize = 0;
        errdefer {
            for (devices[0..created]) |*device| device.deinit(allocator);
            allocator.free(devices);
        }
        while (created < count) : (created += 1) {
            var handle: ?*anyopaque = null;
            if (self.handle_fn(@intCast(created), &handle) != 0) return error.NvmlError;
            var name_buffer: [96]u8 = undefined;
            if (self.name_fn(handle, &name_buffer, name_buffer.len) != 0) return error.NvmlError;
            var pci: PciInfo = undefined;
            if (self.pci_fn(handle, &pci) != 0) return error.NvmlError;
            devices[created] = .{
                .index = @intCast(created),
                .name = try allocator.dupe(u8, std.mem.sliceTo(&name_buffer, 0)),
                .bus_id = try allocator.dupe(u8, std.mem.sliceTo(&pci.bus_id, 0)),
                .domain = pci.domain,
                .bus = pci.bus,
                .device = pci.device,
            };
        }
        return devices;
    }
};

pub fn available() bool {
    var adapter = Adapter.init() catch return false;
    defer adapter.deinit();
    adapter.runtimeInit() catch return false;
    adapter.runtimeShutdown();
    return true;
}

test "nvml: probe exposes GPU name and PCI bus id" {
    var adapter = Adapter.init() catch |err| switch (err) {
        error.RuntimeNotFound => return,
        else => return err,
    };
    defer adapter.deinit();
    try adapter.runtimeInit();
    defer adapter.runtimeShutdown();

    const devices = try adapter.probe(std.testing.allocator);
    defer {
        for (devices) |*device| device.deinit(std.testing.allocator);
        std.testing.allocator.free(devices);
    }
    try std.testing.expect(devices.len >= 1);
    try std.testing.expect(devices[0].name.len > 0);
    try std.testing.expect(devices[0].bus_id.len > 0);
}
