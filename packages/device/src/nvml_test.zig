//! Independent C-layout and allocation-failure probes for the NVML adapter.
const std = @import("std");
const nvml = @import("nvml.zig");
const endian = @import("builtin").cpu.arch.endian();

const Mock = struct {
    var status: c_int = 0;

    fn init() callconv(.c) c_int {
        return status;
    }
    fn shutdown() callconv(.c) c_int {
        return 0;
    }
    fn count(out: *c_uint) callconv(.c) c_int {
        out.* = 1;
        return 0;
    }
    fn handle(index: c_uint, out: *?*anyopaque) callconv(.c) c_int {
        if (index != 0) return 2;
        out.* = @ptrFromInt(1);
        return 0;
    }
    fn name(_: ?*anyopaque, out: [*]u8, capacity: c_uint) callconv(.c) c_int {
        const value = "mock GPU";
        if (capacity <= value.len) return 7;
        @memset(out[0..capacity], 0);
        @memcpy(out[0..value.len], value);
        return 0;
    }
    fn pci(_: ?*anyopaque, out: *nvml.PciInfo) callconv(.c) c_int {
        // nvmlPciInfo_t from nvml.h: legacy bus ID [0,16), five u32 fields,
        // followed by the full bus ID [36,68). Do not use Zig field offsets.
        const bytes: *[68]u8 = @ptrCast(out);
        @memset(bytes, 0);
        @memcpy(bytes[0..10], "legacy-pci");
        std.mem.writeInt(u32, bytes[16..20], 0xabcd, endian);
        std.mem.writeInt(u32, bytes[20..24], 0x42, endian);
        std.mem.writeInt(u32, bytes[24..28], 5, endian);
        std.mem.writeInt(u32, bytes[28..32], 0x1020_10de, endian);
        std.mem.writeInt(u32, bytes[32..36], 0x1234_5678, endian);
        @memcpy(bytes[36..48], "abcd:42:05.0");
        return 0;
    }

    fn adapter() nvml.Adapter {
        return .{ .lib = undefined, .init_fn = init, .shutdown_fn = shutdown, .count_fn = count, .handle_fn = handle, .name_fn = name, .pci_fn = pci };
    }
};

test "nvml: driver mismatch and missing driver stay distinct from permission failures" {
    var adapter = Mock.adapter();
    defer Mock.status = 0;
    Mock.status = 18;
    try std.testing.expectError(error.DriverVersionMismatch, adapter.runtimeInit());
    Mock.status = 9;
    try std.testing.expectError(error.DriverNotLoaded, adapter.runtimeInit());
    Mock.status = 3;
    try std.testing.expectError(error.RuntimeNotSupported, adapter.runtimeInit());
    Mock.status = 4;
    try std.testing.expectError(error.NvmlError, adapter.runtimeInit());
    Mock.status = 999;
    try std.testing.expectError(error.NvmlError, adapter.runtimeInit());
    Mock.status = 0;
    try adapter.runtimeInit();
}

test "nvml: probe decodes the full C PCI tuple instead of its legacy byte range" {
    try std.testing.expectEqual(@as(usize, 68), @sizeOf(nvml.PciInfo));
    var adapter = Mock.adapter();
    const devices = try adapter.probe(std.testing.allocator);
    defer {
        for (devices) |*device| device.deinit(std.testing.allocator);
        std.testing.allocator.free(devices);
    }
    try std.testing.expectEqual(@as(usize, 1), devices.len);
    try std.testing.expectEqualStrings("mock GPU", devices[0].name);
    try std.testing.expectEqualStrings("abcd:42:05.0", devices[0].bus_id);
    try std.testing.expectEqual(@as(u32, 0xabcd), devices[0].domain);
    try std.testing.expectEqual(@as(u32, 0x42), devices[0].bus);
    try std.testing.expectEqual(@as(u32, 5), devices[0].device);
}

test "nvml: a failed bus ID allocation releases the preceding GPU name" {
    var adapter = Mock.adapter();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    try std.testing.expectError(error.OutOfMemory, adapter.probe(failing.allocator()));
    try std.testing.expect(failing.has_induced_failure);
}
