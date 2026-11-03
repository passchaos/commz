//! Cross-machine transport scaffolding. All backends are declared so the
//! dependency direction and configuration surface are stable, but none are
//! implemented yet. `netz` owns the actual TCP/QUIC/HTTP codecs.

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

pub const Status = enum {
    scaffolded,
    implemented,
};

pub fn status() Status {
    return .scaffolded;
}

pub fn available(backend: Backend) bool {
    _ = backend;
    return false;
}

test "transport: every backend reports unavailable until netz integration lands" {
    for (std.enums.values(Backend)) |backend| {
        try std.testing.expect(!available(backend));
    }
}
