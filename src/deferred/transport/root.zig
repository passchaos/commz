//! Cross-machine transport. TCP, HTTP/2 (h2c), HTTP/3 over QUIC and
//! WebTransport datagram adapters are implemented over `netz` + `zio`; RDMA and
//! DPDK remain unavailable. `netz` owns the network codecs and runtime.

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
pub const webtransport = @import("webtransport.zig");
pub const tls = @import("tls.zig");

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
        .tcp, .http2, .http3, .webtransport => true,
        else => false,
    };
}

test "transport: TCP, HTTP/2, HTTP/3 and WebTransport backends are currently available" {
    for (std.enums.values(Backend)) |backend| {
        const expected = backend == .tcp or backend == .http2 or backend == .http3 or backend == .webtransport;
        try std.testing.expectEqual(expected, available(backend));
    }
}
