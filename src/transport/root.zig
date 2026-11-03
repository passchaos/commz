//! Cross-machine transport. TCP is implemented as a bounded-frame adapter over
//! `netz` + `zio`; QUIC/HTTP2/HTTP3/WebTransport/RDMA/DPDK remain unavailable.
//! `netz` owns the network codecs and runtime.

const std = @import("std");

pub const Backend = enum {
    tcp,
    quic,
    http2,
    http3,
    webtransport,
    rdma,
    dpdk,
};

pub const Config = struct {
    backend: Backend = .quic,
    endpoint: []const u8 = "",
    tls: bool = true,
    compression: bool = false,
};

pub const tcp = @import("tcp.zig");
pub const http2 = @import("http2.zig");
pub const http3 = @import("http3.zig");

pub const Status = enum {
    scaffolded,
    partial,
    implemented,
};

pub fn status() Status {
    return .partial;
}

pub fn available(backend: Backend) bool {
    return switch (backend) {
        .tcp, .http2, .http3 => true,
        else => false,
    };
}

test "transport: TCP, HTTP/2 and HTTP/3 backends are currently available" {
    for (std.enums.values(Backend)) |backend| {
        const expected = backend == .tcp or backend == .http2 or backend == .http3;
        try std.testing.expectEqual(expected, available(backend));
    }
}
