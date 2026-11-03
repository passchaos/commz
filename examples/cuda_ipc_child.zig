//! Helper process for the CUDA IPC cross-process test. It reads a 64-byte
//! handle and expected 4-byte pattern from environment variables, opens the
//! handle in a freshly initialized CUDA context, and verifies the bytes.

const std = @import("std");
const commz = @import("commz");

pub fn main() !void {
    const handle_hex_ptr = std.c.getenv("COMMZ_CUDA_HANDLE_HEX") orelse return error.MissingHandle;
    const expected_hex_ptr = std.c.getenv("COMMZ_CUDA_EXPECTED_HEX") orelse return error.MissingExpected;
    const handle_hex = std.mem.span(handle_hex_ptr);
    const expected_hex = std.mem.span(expected_hex_ptr);
    if (handle_hex.len != 128 or expected_hex.len != 8) return error.InvalidEnvironment;

    var handle: commz.device.cuda_ipc.Handle = undefined;
    for (0..64) |index| {
        handle.bytes[index] = try std.fmt.parseInt(u8, handle_hex[2 * index .. 2 * index + 2], 16);
    }

    var expected: [4]u8 = undefined;
    for (0..4) |index| {
        expected[index] = try std.fmt.parseInt(u8, expected_hex[2 * index .. 2 * index + 2], 16);
    }

    var cuda = commz.device.cuda_ipc.Cuda.init() catch return error.CudaUnavailable;
    defer cuda.deinit();
    try cuda.selectDevice(0);

    var buffer = try cuda.openHandle(handle, std.heap.page_size_min);
    defer buffer.deinit();
    var actual: [4]u8 = undefined;
    try buffer.read(&actual);
    if (!std.mem.eql(u8, &actual, &expected)) return error.PatternMismatch;
}
