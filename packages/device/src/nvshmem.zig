//! Dynamic NVSHMEM adapter. The vendor library is optional; absence is reported
//! as `error.RuntimeNotFound` and `available() == false`.

const std = @import("std");

pub const Error = error{
    RuntimeNotFound,
    MissingSymbol,
};

pub const Adapter = struct {
    lib: std.DynLib,
    init_fn: *const fn () callconv(.c) void,
    finalize_fn: *const fn () callconv(.c) void,
    my_pe_fn: *const fn () callconv(.c) c_int,
    n_pes_fn: *const fn () callconv(.c) c_int,
    malloc_fn: *const fn (usize) callconv(.c) ?*anyopaque,
    free_fn: *const fn (?*anyopaque) callconv(.c) void,

    pub fn init() Error!Adapter {
        var lib = std.DynLib.open("libnvshmem_host.so") catch
            std.DynLib.open("libnvshmem.so") catch return error.RuntimeNotFound;
        errdefer lib.close();
        const init_fn = lib.lookup(*const fn () callconv(.c) void, "nvshmem_init") orelse return error.MissingSymbol;
        const finalize_fn = lib.lookup(*const fn () callconv(.c) void, "nvshmem_finalize") orelse return error.MissingSymbol;
        const my_pe_fn = lib.lookup(*const fn () callconv(.c) c_int, "nvshmem_my_pe") orelse return error.MissingSymbol;
        const n_pes_fn = lib.lookup(*const fn () callconv(.c) c_int, "nvshmem_n_pes") orelse return error.MissingSymbol;
        const malloc_fn = lib.lookup(*const fn (usize) callconv(.c) ?*anyopaque, "nvshmem_malloc") orelse return error.MissingSymbol;
        const free_fn = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "nvshmem_free") orelse return error.MissingSymbol;
        return .{
            .lib = lib,
            .init_fn = init_fn,
            .finalize_fn = finalize_fn,
            .my_pe_fn = my_pe_fn,
            .n_pes_fn = n_pes_fn,
            .malloc_fn = malloc_fn,
            .free_fn = free_fn,
        };
    }

    pub fn deinit(self: *Adapter) void {
        self.lib.close();
    }

    pub fn initRuntime(self: *Adapter) void {
        self.init_fn();
    }

    pub fn finalizeRuntime(self: *Adapter) void {
        self.finalize_fn();
    }

    pub fn myPe(self: *Adapter) c_int {
        return self.my_pe_fn();
    }

    pub fn nPes(self: *Adapter) c_int {
        return self.n_pes_fn();
    }

    pub fn alloc(self: *Adapter, size: usize) ?*anyopaque {
        return self.malloc_fn(size);
    }

    pub fn free(self: *Adapter, ptr: ?*anyopaque) void {
        self.free_fn(ptr);
    }
};

pub fn available() bool {
    var adapter = Adapter.init() catch return false;
    defer adapter.deinit();
    return true;
}

test "nvshmem: absent runtime is reported" {
    var adapter = Adapter.init() catch |err| switch (err) {
        error.RuntimeNotFound => return,
        else => return err,
    };
    defer adapter.deinit();
    try std.testing.expect(available());
}
