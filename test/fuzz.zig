//! Bounded randomized parser tests. Run with `zig build fuzz`.
//!
//! Zig 0.16.0's `-ffuzz` test runner is not usable on this host, so these are
//! deterministic random-corpus tests: they exercise the same bounded parsers
//! with reproducible inputs and can be extended into a full fuzz target when
//! the toolchain runner is fixed.

const std = @import("std");
const commz = @import("commz");

const iterations = 20_000;

test "fuzz: control records" {
    var prng = std.Random.DefaultPrng.init(0x434d_5a43);
    const random = prng.random();
    var index: usize = 0;
    while (index < iterations) : (index += 1) {
        var bytes: [@sizeOf(commz.ipc.ControlMessage)]u8 = undefined;
        random.bytes(&bytes);
        const message = std.mem.bytesToValue(commz.ipc.ControlMessage, &bytes);
        _ = message.validate() catch {};
    }
}

test "fuzz: segment layout" {
    var prng = std.Random.DefaultPrng.init(0x5348_4d41);
    const random = prng.random();
    var index: usize = 0;
    while (index < iterations) : (index += 1) {
        _ = commz.abi.Layout.compute(
            random.int(u64),
            random.int(u64),
            random.int(u64),
            random.int(u32),
            random.int(u32),
            random.int(u16),
            random.int(u16),
            random.int(u64),
        ) catch {};
    }
}

test "fuzz: RPC headers" {
    var prng = std.Random.DefaultPrng.init(0x5250_4331);
    const random = prng.random();
    var index: usize = 0;
    while (index < iterations) : (index += 1) {
        var request_bytes: [@sizeOf(commz.rpc.wire.RequestHeader)]u8 = undefined;
        random.bytes(&request_bytes);
        const request = std.mem.bytesToValue(commz.rpc.wire.RequestHeader, &request_bytes);
        _ = request.validate(0) catch {};

        var reply_bytes: [@sizeOf(commz.rpc.wire.ReplyHeader)]u8 = undefined;
        random.bytes(&reply_bytes);
        const reply = std.mem.bytesToValue(commz.rpc.wire.ReplyHeader, &reply_bytes);
        _ = reply.validate(0) catch {};
    }
}

test "fuzz: message handles" {
    var prng = std.Random.DefaultPrng.init(0x4844_4c45);
    const random = prng.random();
    var index: usize = 0;
    while (index < iterations) : (index += 1) {
        var handle_bytes: [@sizeOf(commz.abi.MessageHandle)]u8 = undefined;
        random.bytes(&handle_bytes);
        const handle = std.mem.bytesToValue(commz.abi.MessageHandle, &handle_bytes);
        _ = handle.isZero();
        _ = handle.eql(handle);
    }
}
