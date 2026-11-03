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
        .tcp => true,
        else => false,
    };
}

test "transport: only the TCP backend is currently available" {
    for (std.enums.values(Backend)) |backend| {
        try std.testing.expectEqual(backend == .tcp, available(backend));
    }
}
