//! Dynamic NCCL adapter. The library is optional; absence is reported as
//! `error.RuntimeNotFound` and `available() == false`.

const std = @import("std");

pub const Error = error{
    RuntimeNotFound,
    MissingSymbol,
    NcclError,
};

pub const Adapter = struct {
    lib: std.DynLib,
    get_version: *const fn (*c_int) callconv(.c) c_int,
    get_error_string: *const fn (c_int) callconv(.c) [*:0]const u8,

    pub fn init() Error!Adapter {
        var lib = std.DynLib.open("libnccl.so.2") catch
            std.DynLib.open("libnccl.so") catch return error.RuntimeNotFound;
        errdefer lib.close();
        const get_version = lib.lookup(*const fn (*c_int) callconv(.c) c_int, "ncclGetVersion") orelse
            return error.MissingSymbol;
        const get_error_string = lib.lookup(*const fn (c_int) callconv(.c) [*:0]const u8, "ncclGetErrorString") orelse
            return error.MissingSymbol;
        return .{ .lib = lib, .get_version = get_version, .get_error_string = get_error_string };
    }

    pub fn deinit(self: *Adapter) void {
        self.lib.close();
    }

    pub fn version(self: *Adapter) Error!c_int {
        var value: c_int = 0;
        if (self.get_version(&value) != 0) return error.NcclError;
        return value;
    }

    pub fn errorString(self: *Adapter, code: c_int) []const u8 {
        return std.mem.span(self.get_error_string(code));
    }
};

pub fn available() bool {
    var adapter = Adapter.init() catch return false;
    defer adapter.deinit();
    return true;
}

test "nccl: absent runtime is reported, present runtime exposes a version" {
    var adapter = Adapter.init() catch |err| switch (err) {
        error.RuntimeNotFound => return,
        else => return err,
    };
    defer adapter.deinit();
    const version = try adapter.version();
    try std.testing.expect(version > 0);
}
