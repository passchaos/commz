//! CUDA IPC adapter loaded dynamically from the CUDA runtime (`libcudart`).
//!
//! The adapter exposes device allocation, host<->device copies, IPC handle
//! generation and handle opening. Cross-process opening must happen in a process
//! that initializes its own CUDA context; the tests here cover allocation,
//! copies and handle generation on a real device when one is available.

const std = @import("std");
const types = @import("types.zig");

pub const Handle = extern struct {
    bytes: [64]u8,
};

pub const Error = error{
    RuntimeNotFound,
    MissingSymbol,
    InitializationFailed,
    AllocationFailed,
    CopyFailed,
    IpcUnsupported,
    IpcFailed,
    InvalidState,
};

const CudaGetDeviceCount = *const fn (*c_int) callconv(.c) c_int;
const CudaSetDevice = *const fn (c_int) callconv(.c) c_int;
const CudaMalloc = *const fn (*?*anyopaque, usize) callconv(.c) c_int;
const CudaFree = *const fn (?*anyopaque) callconv(.c) c_int;
const CudaMemcpy = *const fn (?*anyopaque, *const anyopaque, usize, c_int) callconv(.c) c_int;
const CudaIpcGetMemHandle = *const fn (*Handle, ?*anyopaque) callconv(.c) c_int;
const CudaIpcOpenMemHandle = *const fn (*?*anyopaque, Handle, c_uint) callconv(.c) c_int;
const CudaIpcCloseMemHandle = *const fn (?*anyopaque) callconv(.c) c_int;

const memcpy_host_to_device: c_int = 1;
const memcpy_device_to_host: c_int = 2;
const ipc_open_lazy: c_uint = 1;

pub const Cuda = struct {
    lib: std.DynLib,
    set_device: CudaSetDevice,
    get_device_count: CudaGetDeviceCount,
    malloc: CudaMalloc,
    free: CudaFree,
    memcpy: CudaMemcpy,
    ipc_get_handle: CudaIpcGetMemHandle,
    ipc_open_handle: CudaIpcOpenMemHandle,
    ipc_close_handle: CudaIpcCloseMemHandle,

    pub fn init() Error!Cuda {
        var lib = std.DynLib.open("libcudart.so.13") catch
            std.DynLib.open("libcudart.so.12") catch
            std.DynLib.open("libcudart.so") catch return error.RuntimeNotFound;
        errdefer lib.close();

        const set_device = lib.lookup(CudaSetDevice, "cudaSetDevice") orelse return error.MissingSymbol;
        const malloc = lib.lookup(CudaMalloc, "cudaMalloc") orelse return error.MissingSymbol;
        const free = lib.lookup(CudaFree, "cudaFree") orelse return error.MissingSymbol;
        const memcpy = lib.lookup(CudaMemcpy, "cudaMemcpy") orelse return error.MissingSymbol;
        const ipc_get = lib.lookup(CudaIpcGetMemHandle, "cudaIpcGetMemHandle") orelse return error.MissingSymbol;
        const ipc_open = lib.lookup(CudaIpcOpenMemHandle, "cudaIpcOpenMemHandle") orelse return error.MissingSymbol;
        const ipc_close = lib.lookup(CudaIpcCloseMemHandle, "cudaIpcCloseMemHandle") orelse return error.MissingSymbol;

        return .{
            .lib = lib,
            .set_device = set_device,
            .get_device_count = lib.lookup(CudaGetDeviceCount, "cudaGetDeviceCount") orelse return error.MissingSymbol,
            .malloc = malloc,
            .free = free,
            .memcpy = memcpy,
            .ipc_get_handle = ipc_get,
            .ipc_open_handle = ipc_open,
            .ipc_close_handle = ipc_close,
        };
    }

    pub fn deinit(self: *Cuda) void {
        self.lib.close();
    }

    pub fn deviceCount(self: *Cuda) Error!u32 {
        var count: c_int = 0;
        if (self.get_device_count(&count) != 0 or count < 0) return error.InitializationFailed;
        return @intCast(count);
    }

    pub fn selectDevice(self: *Cuda, ordinal: c_int) Error!void {
        if (self.set_device(ordinal) != 0) return error.InitializationFailed;
    }

    pub fn alloc(self: *Cuda, size: usize) Error!DeviceBuffer {
        if (size == 0) return error.InvalidState;
        var ptr: ?*anyopaque = null;
        if (self.malloc(&ptr, size) != 0) return error.AllocationFailed;
        return .{ .cuda = self, .ptr = ptr.?, .size = size };
    }

    pub fn openHandle(self: *Cuda, handle: Handle, size: usize) Error!DeviceBuffer {
        var ptr: ?*anyopaque = null;
        if (self.ipc_open_handle(&ptr, handle, ipc_open_lazy) != 0) return error.IpcFailed;
        return .{ .cuda = self, .ptr = ptr.?, .size = size, .opened = true };
    }
};

pub const DeviceBuffer = struct {
    cuda: *Cuda,
    ptr: ?*anyopaque,
    size: usize,
    opened: bool = false,
    freed: bool = false,

    pub fn deinit(self: *DeviceBuffer) void {
        if (self.freed) return;
        self.freed = true;
        if (self.opened) {
            _ = self.cuda.ipc_close_handle(self.ptr);
        } else {
            _ = self.cuda.free(self.ptr);
        }
    }

    pub fn write(self: *DeviceBuffer, bytes: []const u8) Error!void {
        if (self.freed or bytes.len > self.size) return error.InvalidState;
        if (self.cuda.memcpy(self.ptr, bytes.ptr, bytes.len, memcpy_host_to_device) != 0) {
            return error.CopyFailed;
        }
    }

    pub fn read(self: *DeviceBuffer, out: []u8) Error!void {
        if (self.freed or out.len > self.size) return error.InvalidState;
        if (self.cuda.memcpy(out.ptr, self.ptr.?, out.len, memcpy_device_to_host) != 0) {
            return error.CopyFailed;
        }
    }

    pub fn ipcHandle(self: *DeviceBuffer) Error!Handle {
        if (self.freed) return error.InvalidState;
        var handle: Handle = undefined;
        if (self.cuda.ipc_get_handle(&handle, self.ptr) != 0) return error.IpcFailed;
        return handle;
    }

    pub fn memoryHandle(self: *const DeviceBuffer, device_id: u32) types.MemoryHandle {
        return .{
            .domain = .device,
            .kind = .cuda_ipc_handle,
            .offset = 0,
            .length = self.size,
            .device_id = device_id,
        };
    }
};

pub fn available() bool {
    var cuda = Cuda.init() catch return false;
    defer cuda.deinit();
    return (cuda.deviceCount() catch return false) > 0;
}

test "cuda: allocate, copy and generate an IPC handle" {
    var cuda = Cuda.init() catch return error.SkipZigTest;
    defer cuda.deinit();
    cuda.selectDevice(0) catch return error.SkipZigTest;

    var buffer = cuda.alloc(4096) catch |err| switch (err) {
        error.AllocationFailed => return error.SkipZigTest,
        else => return err,
    };
    defer buffer.deinit();

    const pattern = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try buffer.write(&pattern);
    var out: [4]u8 = undefined;
    try buffer.read(&out);
    try std.testing.expectEqualSlices(u8, &pattern, &out);

    const handle = try buffer.ipcHandle();
    try std.testing.expect(!std.mem.eql(u8, &handle.bytes, &([_]u8{0} ** 64)));
    try std.testing.expectEqual(@as(u64, 4096), buffer.memoryHandle(0).length);
}

test "cuda: zero-size allocation is rejected" {
    var cuda = Cuda.init() catch return error.SkipZigTest;
    defer cuda.deinit();
    try std.testing.expectError(error.InvalidState, cuda.alloc(0));
}

test "cuda: IPC handle opens in a separately exec'd helper process" {
    const helper_path = std.c.getenv("COMMZ_CUDA_IPC_HELPER") orelse return error.SkipZigTest;

    var cuda = Cuda.init() catch return error.SkipZigTest;
    defer cuda.deinit();
    cuda.selectDevice(0) catch return error.SkipZigTest;

    var buffer = cuda.alloc(std.heap.page_size_min) catch |err| switch (err) {
        error.AllocationFailed => return error.SkipZigTest,
        else => return err,
    };
    defer buffer.deinit();

    const pattern = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try buffer.write(&pattern);
    const handle = try buffer.ipcHandle();

    var handle_hex: [128]u8 = undefined;
    encodeHex(&handle_hex, &handle.bytes);
    var handle_env_buffer: [160]u8 = undefined;
    const handle_env = try std.fmt.bufPrintZ(handle_env_buffer[0..], "COMMZ_CUDA_HANDLE_HEX={s}", .{handle_hex});
    const expected_env: [:0]const u8 = "COMMZ_CUDA_EXPECTED_HEX=deadbeef";

    var argv = [_]?[*:0]const u8{ helper_path, null };
    var envp = [_]?[*:0]const u8{ handle_env.ptr, expected_env.ptr, null };

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = std.c.execve(helper_path, @ptrCast(&argv), @ptrCast(&envp));
        std.c._exit(127);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    if (status != 0) return error.ChildProcessFailed;
}

fn encodeHex(out: *[128]u8, bytes: *const [64]u8) void {
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, index| {
        out[2 * index] = digits[byte >> 4];
        out[2 * index + 1] = digits[byte & 0x0F];
    }
}
