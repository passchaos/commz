//! Minimal UDP transport for RTPS on Linux.
//!
//! Sockets are non-blocking and reused across the participant lifetime. The
//! wrapper deliberately exposes raw datagram semantics (no streams, no
//! buffering) because RTPS is datagram-oriented and the receive path must stay
//! zero-copy.

const std = @import("std");
const linux = std.os.linux;

pub const Error = error{
    SocketFailed,
    BindFailed,
    MulticastJoinFailed,
    SendFailed,
    WouldBlock,
    AddressInUse,
    InvalidAddress,
};

pub const Address = struct {
    family: Family = .v4,
    /// Transport carrying this address. UDP addresses use `sendto`; TCP
    /// addresses select a stream connection instead.
    kind: Kind = .udp,
    ip: [4]u8 = .{ 0, 0, 0, 0 },
    ip6: [16]u8 = [_]u8{0} ** 16,
    port: u16 = 0,
    /// FastDDS RTCP logical port. Zero for datagram transports and for TCP
    /// peers that use a single stream endpoint (CycloneDDS).
    logical_port: u16 = 0,
    scope_id: u32 = 0,

    pub const Family = enum(u8) { v4, v6 };
    pub const Kind = enum(u8) { udp, tcp };

    pub fn v4(ip: [4]u8, port: u16) Address {
        return .{ .family = .v4, .ip = ip, .port = port };
    }

    pub fn v6(ip: [16]u8, port: u16, scope_id: u32) Address {
        return .{ .family = .v6, .ip6 = ip, .port = port, .scope_id = scope_id };
    }

    pub fn tcpV4(ip: [4]u8, port: u16) Address {
        return .{ .family = .v4, .kind = .tcp, .ip = ip, .port = port };
    }

    pub fn tcpV6(ip: [16]u8, port: u16, scope_id: u32) Address {
        return .{ .family = .v6, .kind = .tcp, .ip6 = ip, .port = port, .scope_id = scope_id };
    }

    pub fn withLogicalPort(self: Address, port: u16) Address {
        var copy = self;
        copy.logical_port = port;
        return copy;
    }

    pub fn eql(a: Address, b: Address) bool {
        if (a.family != b.family or a.kind != b.kind or a.port != b.port) return false;
        return switch (a.family) {
            .v4 => std.mem.eql(u8, &a.ip, &b.ip),
            .v6 => std.mem.eql(u8, &a.ip6, &b.ip6) and a.scope_id == b.scope_id,
        };
    }

    pub fn format(self: Address, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.kind == .tcp) try writer.print("tcp/", .{});
        switch (self.family) {
            .v4 => try writer.print("{d}.{d}.{d}.{d}:{d}", .{ self.ip[0], self.ip[1], self.ip[2], self.ip[3], self.port }),
            .v6 => {
                try writer.print("[", .{});
                var i: usize = 0;
                while (i < 16) : (i += 2) {
                    if (i != 0) try writer.print(":", .{});
                    try writer.print("{x:0>2}{x:0>2}", .{ self.ip6[i], self.ip6[i + 1] });
                }
                try writer.print("]:{d}", .{self.port});
            },
        }
        if (self.logical_port != 0) try writer.print("/{d}", .{self.logical_port});
    }
};

fn ip4ToU32(ip: [4]u8) u32 {
    return @as(u32, ip[0]) |
        (@as(u32, ip[1]) << 8) |
        (@as(u32, ip[2]) << 16) |
        (@as(u32, ip[3]) << 24);
}

fn u32ToIp4(value: u32) [4]u8 {
    return .{
        @intCast(value & 0xff),
        @intCast((value >> 8) & 0xff),
        @intCast((value >> 16) & 0xff),
        @intCast((value >> 24) & 0xff),
    };
}

pub fn writeSockaddr(addr: Address, storage: *linux.sockaddr.storage) linux.socklen_t {
    switch (addr.family) {
        .v4 => {
            const sa: *linux.sockaddr.in = @ptrCast(@alignCast(storage));
            sa.* = .{
                .family = linux.AF.INET,
                .port = std.mem.nativeToBig(u16, addr.port),
                .addr = ip4ToU32(addr.ip),
            };
            return @sizeOf(linux.sockaddr.in);
        },
        .v6 => {
            const sa: *linux.sockaddr.in6 = @ptrCast(@alignCast(storage));
            sa.* = .{
                .family = linux.AF.INET6,
                .port = std.mem.nativeToBig(u16, addr.port),
                .flowinfo = 0,
                .addr = addr.ip6,
                .scope_id = addr.scope_id,
            };
            return @sizeOf(linux.sockaddr.in6);
        },
    }
}

pub fn fromSockaddr(storage: *const linux.sockaddr.storage) Address {
    if (storage.family == linux.AF.INET6) {
        const sa: *const linux.sockaddr.in6 = @ptrCast(@alignCast(storage));
        return .{
            .family = .v6,
            .ip6 = sa.addr,
            .port = std.mem.bigToNative(u16, sa.port),
            .scope_id = sa.scope_id,
        };
    }
    const sa: *const linux.sockaddr.in = @ptrCast(@alignCast(storage));
    return .{
        .family = .v4,
        .ip = u32ToIp4(sa.addr),
        .port = std.mem.bigToNative(u16, sa.port),
    };
}

const MReq = extern struct {
    multiaddr: u32,
    interface: u32,
};

pub const Options = struct {
    family: Address.Family = .v4,
    reuse: bool = true,
    nonblocking: bool = true,
    multicast_group: ?[4]u8 = null,
    /// IPv6 multicast group. Requires `interface_index` to be set.
    multicast_group_v6: ?[16]u8 = null,
    interface: [4]u8 = .{ 0, 0, 0, 0 },
    /// Additional IPv4 interfaces that join the multicast group. Egress
    /// selection is per send through `setMulticastInterface`.
    multicast_interfaces: []const [4]u8 = &.{},
    /// Interface index used for IPv6 multicast joins and egress.
    interface_index: u32 = 0,
    receive_buffer_bytes: ?u32 = 4 * 1024 * 1024,
    send_buffer_bytes: ?u32 = 4 * 1024 * 1024,
    multicast_loop: bool = true,
    multicast_ttl: u8 = 1,
};

/// `struct ipv6_mreq` from the Linux IPv6 socket API.
const Ipv6Mreq = extern struct {
    multiaddr: [16]u8,
    interface: u32,
};

/// RTPS IPv6 SPDP group. The last 32 bits mirror the standard IPv4 group
/// (239.255.0.1) so both stacks agree on the multicast scope.
pub const DEFAULT_MULTICAST_GROUP_V6: [16]u8 = .{
    0xff, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0xff, 0xff, 0xef, 0xff, 0x00, 0x01,
};

/// Find the interface index that owns `ip6` by reading `/proc/net/if_inet6`.
/// Returns null when the address is not assigned to a local interface.
pub fn interfaceIndexForIp6(ip6: [16]u8) ?u32 {
    const fd_rc = linux.open("/proc/net/if_inet6", .{ .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var buf: [8192]u8 = undefined;
    const read_rc = linux.read(fd, &buf, buf.len);
    if (linux.errno(read_rc) != .SUCCESS) return null;
    const len: usize = @intCast(read_rc);
    var lines = std.mem.splitScalar(u8, buf[0..len], '\n');
    while (lines.next()) |line| {
        // <32 hex address> <2 hex index> <2 hex prefix> <2 hex scope> ...
        if (line.len < 35) continue;
        var parsed: [16]u8 = undefined;
        var i: usize = 0;
        var valid = true;
        while (i < 16) : (i += 1) {
            parsed[i] = std.fmt.parseInt(u8, line[i * 2 ..][0..2], 16) catch {
                valid = false;
                break;
            };
        }
        if (!valid or !std.mem.eql(u8, &parsed, &ip6)) continue;
        return std.fmt.parseInt(u32, line[33..35], 16) catch null;
    }
    return null;
}

pub const Socket = struct {
    fd: i32,

    pub fn open(bind_addr: Address, opts: Options) Error!Socket {
        const nonblock: u32 = if (opts.nonblocking) linux.SOCK.NONBLOCK else 0;
        const sock_type: u32 = linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | nonblock;
        const domain: u32 = if (opts.family == .v6) linux.AF.INET6 else linux.AF.INET;
        const rc = linux.socket(domain, sock_type, linux.IPPROTO.UDP);
        if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
        const fd: i32 = @intCast(rc);
        errdefer _ = linux.close(fd);

        if (opts.reuse) {
            const one: c_int = 1;
            _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int));
            _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEPORT, std.mem.asBytes(&one), @sizeOf(c_int));
        }
        if (opts.receive_buffer_bytes) |bytes| {
            const value: c_int = @intCast(@min(bytes, @as(u32, std.math.maxInt(i32))));
            _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVBUF, std.mem.asBytes(&value), @sizeOf(c_int));
        }
        if (opts.send_buffer_bytes) |bytes| {
            const value: c_int = @intCast(@min(bytes, @as(u32, std.math.maxInt(i32))));
            _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&value), @sizeOf(c_int));
        }

        var storage: linux.sockaddr.storage = undefined;
        const addr_len = writeSockaddr(bind_addr, &storage);
        const bind_rc = linux.bind(fd, @ptrCast(&storage), addr_len);
        const bind_err = linux.errno(bind_rc);
        if (bind_err != .SUCCESS) {
            if (bind_err == .ADDRINUSE) return error.AddressInUse;
            return error.BindFailed;
        }

        if (opts.family == .v4) {
            if (opts.multicast_group) |group| {
                const iface_addr = ip4ToU32(opts.interface);
                if (iface_addr != 0) {
                    _ = linux.setsockopt(fd, linux.IPPROTO.IP, linux.IP.MULTICAST_IF, std.mem.asBytes(&iface_addr), @sizeOf(u32));
                }
                const loop: c_int = @intFromBool(opts.multicast_loop);
                _ = linux.setsockopt(fd, linux.IPPROTO.IP, linux.IP.MULTICAST_LOOP, std.mem.asBytes(&loop), @sizeOf(c_int));
                const ttl: c_int = opts.multicast_ttl;
                _ = linux.setsockopt(fd, linux.IPPROTO.IP, linux.IP.MULTICAST_TTL, std.mem.asBytes(&ttl), @sizeOf(c_int));

                var mreq = MReq{
                    .multiaddr = ip4ToU32(group),
                    .interface = ip4ToU32(opts.interface),
                };
                const join_rc = linux.setsockopt(
                    fd,
                    linux.IPPROTO.IP,
                    linux.IP.ADD_MEMBERSHIP,
                    std.mem.asBytes(&mreq),
                    @sizeOf(MReq),
                );
                if (linux.errno(join_rc) != .SUCCESS) return error.MulticastJoinFailed;
                for (opts.multicast_interfaces) |extra| {
                    const extra_addr = ip4ToU32(extra);
                    if (extra_addr == 0 or extra_addr == ip4ToU32(opts.interface)) continue;
                    var extra_req = MReq{
                        .multiaddr = ip4ToU32(group),
                        .interface = extra_addr,
                    };
                    const extra_rc = linux.setsockopt(
                        fd,
                        linux.IPPROTO.IP,
                        linux.IP.ADD_MEMBERSHIP,
                        std.mem.asBytes(&extra_req),
                        @sizeOf(MReq),
                    );
                    if (linux.errno(extra_rc) != .SUCCESS) return error.MulticastJoinFailed;
                }
            }
        } else {
            if (opts.multicast_group_v6) |group| {
                if (opts.interface_index != 0) {
                    const ifindex = opts.interface_index;
                    _ = linux.setsockopt(fd, linux.IPPROTO.IPV6, linux.IPV6.MULTICAST_IF, std.mem.asBytes(&ifindex), @sizeOf(u32));
                }
                const loop: c_int = @intFromBool(opts.multicast_loop);
                _ = linux.setsockopt(fd, linux.IPPROTO.IPV6, linux.IPV6.MULTICAST_LOOP, std.mem.asBytes(&loop), @sizeOf(c_int));
                const hops: c_int = opts.multicast_ttl;
                _ = linux.setsockopt(fd, linux.IPPROTO.IPV6, linux.IPV6.MULTICAST_HOPS, std.mem.asBytes(&hops), @sizeOf(c_int));

                var mreq = Ipv6Mreq{
                    .multiaddr = group,
                    .interface = opts.interface_index,
                };
                const join_rc = linux.setsockopt(
                    fd,
                    linux.IPPROTO.IPV6,
                    linux.IPV6.ADD_MEMBERSHIP,
                    std.mem.asBytes(&mreq),
                    @sizeOf(Ipv6Mreq),
                );
                if (linux.errno(join_rc) != .SUCCESS) return error.MulticastJoinFailed;
            }
        }

        return .{ .fd = fd };
    }

    pub fn close(self: *Socket) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    pub fn sendTo(self: Socket, dest: Address, data: []const u8) Error!void {
        var storage: linux.sockaddr.storage = undefined;
        const addr_len = writeSockaddr(dest, &storage);
        var retries: usize = 0;
        while (true) {
            const rc = linux.sendto(self.fd, data.ptr, data.len, 0, @ptrCast(&storage), addr_len);
            const err = linux.errno(rc);
            if (err == .SUCCESS) return;
            if (err == .AGAIN or err == .NOBUFS) {
                // Non-blocking sockets report EAGAIN when the send buffer is
                // full and ENOBUFS when the qdisc rejects the packet. Wait for
                // writability instead of dropping; the retry budget bounds the
                // stall.
                if (retries >= 200) return error.WouldBlock;
                retries += 1;
                var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                _ = std.posix.poll(&fds, 5) catch return error.SendFailed;
                continue;
            }
            return error.SendFailed;
        }
    }

    /// Scatter/gather variant of `sendTo` for the unprotected UDP path. The
    /// kernel copies every iovec into one datagram; callers avoid assembling
    /// a contiguous payload first.
    pub fn sendToVec(self: Socket, dest: Address, iovecs: []const std.posix.iovec_const) Error!void {
        var storage: linux.sockaddr.storage = undefined;
        const addr_len = writeSockaddr(dest, &storage);
        const msg: linux.msghdr_const = .{
            .name = @ptrCast(&storage),
            .namelen = addr_len,
            .iov = iovecs.ptr,
            .iovlen = iovecs.len,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
        var retries: usize = 0;
        while (true) {
            const rc = linux.sendmsg(self.fd, &msg, 0);
            const err = linux.errno(rc);
            if (err == .SUCCESS) return;
            if (err == .AGAIN or err == .NOBUFS) {
                if (retries >= 200) return error.WouldBlock;
                retries += 1;
                var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                _ = std.posix.poll(&fds, 5) catch return error.SendFailed;
                continue;
            }
            return error.SendFailed;
        }
    }

    /// Select the egress interface for IPv4 multicast sends. A zero address
    /// restores the kernel's default-route selection.
    pub fn setMulticastInterface(self: Socket, ip: [4]u8) void {
        if (self.fd < 0) return;
        const iface = ip4ToU32(ip);
        _ = linux.setsockopt(
            self.fd,
            linux.IPPROTO.IP,
            linux.IP.MULTICAST_IF,
            std.mem.asBytes(&iface),
            @sizeOf(u32),
        );
    }

    pub const RecvBuffer = struct {
        data: []u8,
        len: usize = 0,
        src: Address = .{},
    };

    /// Receive up to 32 datagrams with one recvmmsg syscall. Returns the number
    /// of datagrams received (0 when the socket would block).
    pub fn recvMany(self: Socket, bufs: []RecvBuffer) Error!usize {
        const max_batch = 32;
        var msgs: [max_batch]linux.mmsghdr = undefined;
        var iovecs: [max_batch]std.posix.iovec = undefined;
        var addrs: [max_batch]linux.sockaddr.storage = undefined;
        const count = @min(bufs.len, max_batch);
        if (count == 0) return 0;
        for (0..count) |i| {
            iovecs[i] = .{ .base = bufs[i].data.ptr, .len = bufs[i].data.len };
            msgs[i] = .{
                .hdr = .{
                    .name = @ptrCast(&addrs[i]),
                    .namelen = @sizeOf(linux.sockaddr.storage),
                    .iov = @ptrCast(&iovecs[i]),
                    .iovlen = 1,
                    .control = null,
                    .controllen = 0,
                    .flags = 0,
                },
                .len = 0,
            };
        }
        const rc = linux.recvmmsg(self.fd, &msgs, @intCast(count), 0, null);
        const err = linux.errno(rc);
        if (err == .SUCCESS) {
            const n: usize = @intCast(rc);
            for (0..n) |i| {
                bufs[i].len = msgs[i].len;
                bufs[i].src = fromSockaddr(&addrs[i]);
            }
            return n;
        }
        if (err == .AGAIN) return 0;
        return error.WouldBlock;
    }

    /// Returns null when no datagram is pending. The source address is filled
    /// in when `src` is non-null.
    pub fn recvFrom(self: Socket, buf: []u8, src: ?*Address) Error!?usize {
        var storage: linux.sockaddr.storage = undefined;
        var slen: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
        const rc = linux.recvfrom(self.fd, buf.ptr, buf.len, 0, @ptrCast(&storage), &slen);
        const err = linux.errno(rc);
        if (err == .SUCCESS) {
            if (src) |out| out.* = fromSockaddr(&storage);
            return @intCast(rc);
        }
        if (err == .AGAIN) return null;
        return error.WouldBlock;
    }
};

/// RTPS port mapping (RTPS 2.5 section 9.6.1.1).
pub const Ports = struct {
    domain_id: u32,
    participant_id: u16,

    pub const PB: u32 = 7400;
    pub const DG: u32 = 250;
    pub const PG: u32 = 2;
    pub const D0: u32 = 0;
    pub const D1: u32 = 10;
    pub const D2: u32 = 1;
    pub const D3: u32 = 11;

    pub fn multicastMetatraffic(domain_id: u32) Error!u16 {
        return portFrom(PB + DG * domain_id + D0);
    }

    pub fn multicastUser(domain_id: u32) Error!u16 {
        return portFrom(PB + DG * domain_id + D2);
    }

    pub fn unicastMetatraffic(domain_id: u32, participant_id: u16) Error!u16 {
        return portFrom(PB + DG * domain_id + D1 + PG * participant_id);
    }

    pub fn unicastUser(domain_id: u32, participant_id: u16) Error!u16 {
        return portFrom(PB + DG * domain_id + D3 + PG * participant_id);
    }

    pub fn resolve(self: Ports) Error!PortSet {
        return .{
            .multicast_metatraffic = try multicastMetatraffic(self.domain_id),
            .multicast_user = try multicastUser(self.domain_id),
            .unicast_metatraffic = try unicastMetatraffic(self.domain_id, self.participant_id),
            .unicast_user = try unicastUser(self.domain_id, self.participant_id),
        };
    }

    fn portFrom(value: u32) Error!u16 {
        if (value == 0 or value > std.math.maxInt(u16)) return error.InvalidAddress;
        return @intCast(value);
    }
};

pub const PortSet = struct {
    multicast_metatraffic: u16,
    multicast_user: u16,
    unicast_metatraffic: u16,
    unicast_user: u16,
};

pub const DEFAULT_MULTICAST_GROUP: [4]u8 = .{ 239, 255, 0, 1 };

/// Determine the local IPv4 address used to reach `dest` by connecting a
/// throwaway UDP socket. Falls back to loopback when no route exists.
pub fn localIpv4(dest: [4]u8) [4]u8 {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, linux.IPPROTO.UDP);
    if (linux.errno(rc) != .SUCCESS) return .{ 127, 0, 0, 1 };
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var storage: linux.sockaddr.storage = undefined;
    const addr_len = writeSockaddr(.{ .ip = dest, .port = 7400 }, &storage);
    if (linux.errno(linux.connect(fd, @ptrCast(&storage), addr_len)) != .SUCCESS) {
        return .{ 127, 0, 0, 1 };
    }
    var out: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.errno(linux.getsockname(fd, @ptrCast(&out), &len)) != .SUCCESS) {
        return .{ 127, 0, 0, 1 };
    }
    const ip = u32ToIp4(out.addr);
    if (ip[0] == 0 and ip[1] == 0 and ip[2] == 0 and ip[3] == 0) return .{ 127, 0, 0, 1 };
    return ip;
}

pub fn sleepMs(ms: u64) void {
    var ts = linux.timespec{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&ts, null);
}

test "RTPS port mapping" {
    const ports = try (Ports{ .domain_id = 0, .participant_id = 0 }).resolve();
    try std.testing.expectEqual(@as(u16, 7400), ports.multicast_metatraffic);
    try std.testing.expectEqual(@as(u16, 7401), ports.multicast_user);
    try std.testing.expectEqual(@as(u16, 7410), ports.unicast_metatraffic);
    try std.testing.expectEqual(@as(u16, 7411), ports.unicast_user);

    const domain42 = try (Ports{ .domain_id = 42, .participant_id = 3 }).resolve();
    try std.testing.expectEqual(@as(u16, 17900), domain42.multicast_metatraffic);
    try std.testing.expectEqual(@as(u16, 17916), domain42.unicast_metatraffic);
    try std.testing.expectEqual(@as(u16, 17917), domain42.unicast_user);
}

test "address conversion" {
    const addr = Address{ .ip = .{ 192, 168, 0, 7 }, .port = 1234 };
    var storage: linux.sockaddr.storage = undefined;
    const len = writeSockaddr(addr, &storage);
    try std.testing.expectEqual(@as(linux.socklen_t, @sizeOf(linux.sockaddr.in)), len);
    const back = fromSockaddr(&storage);
    try std.testing.expect(back.eql(addr));

    const addr6 = Address.v6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, 4321, 0);
    const len6 = writeSockaddr(addr6, &storage);
    try std.testing.expectEqual(@as(linux.socklen_t, @sizeOf(linux.sockaddr.in6)), len6);
    const back6 = fromSockaddr(&storage);
    try std.testing.expect(back6.eql(addr6));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, &back6.ip6);
}

test "open, bind and send datagram" {
    var recv_sock = try Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer recv_sock.close();

    // Discover the ephemeral port chosen by the kernel.
    var storage: linux.sockaddr.storage = undefined;
    var slen: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
    const rc = linux.getsockname(recv_sock.fd, @ptrCast(&storage), &slen);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const bound = fromSockaddr(&storage);

    var send_sock = try Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer send_sock.close();
    try send_sock.sendTo(bound, "ping");

    var buf: [64]u8 = undefined;
    var src: Address = undefined;
    var received: ?usize = null;
    var attempts: usize = 0;
    while (received == null and attempts < 1000) : (attempts += 1) {
        received = try recv_sock.recvFrom(&buf, &src);
        if (received == null) sleepMs(1);
    }
    try std.testing.expect(received != null);
    try std.testing.expectEqualStrings("ping", buf[0..received.?]);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &src.ip);
    try std.testing.expect(src.port != 0);
}

test "scatter/gather send concatenates iovecs" {
    var recv_sock = try Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer recv_sock.close();

    var storage: linux.sockaddr.storage = undefined;
    var slen: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
    const rc = linux.getsockname(recv_sock.fd, @ptrCast(&storage), &slen);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const bound = fromSockaddr(&storage);

    var send_sock = try Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer send_sock.close();
    const header = "hdr:";
    const payload = "payload";
    const padding = [_]u8{ 0, 0 };
    const iovecs = [_]std.posix.iovec_const{
        .{ .base = header.ptr, .len = header.len },
        .{ .base = payload.ptr, .len = payload.len },
        .{ .base = padding[0..].ptr, .len = padding.len },
    };
    try send_sock.sendToVec(bound, &iovecs);

    var buf: [64]u8 = undefined;
    var src: Address = undefined;
    var received: ?usize = null;
    var attempts: usize = 0;
    while (received == null and attempts < 1000) : (attempts += 1) {
        received = try recv_sock.recvFrom(&buf, &src);
        if (received == null) sleepMs(1);
    }
    try std.testing.expect(received != null);
    try std.testing.expectEqualStrings("hdr:payload\x00\x00", buf[0..received.?]);
}

test "IPv6 socket send and receive" {
    const loopback6 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    var recv_sock = try Socket.open(.{ .family = .v6, .ip6 = loopback6, .port = 0 }, .{ .family = .v6 });
    defer recv_sock.close();

    var storage: linux.sockaddr.storage = undefined;
    var slen: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
    const rc = linux.getsockname(recv_sock.fd, @ptrCast(&storage), &slen);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const bound = fromSockaddr(&storage);
    try std.testing.expectEqual(Address.Family.v6, bound.family);

    var send_sock = try Socket.open(.{ .family = .v6, .ip6 = loopback6, .port = 0 }, .{ .family = .v6 });
    defer send_sock.close();
    try send_sock.sendTo(bound, "ping6");

    var buf: [64]u8 = undefined;
    var src: Address = undefined;
    var received: ?usize = null;
    var attempts: usize = 0;
    while (received == null and attempts < 1000) : (attempts += 1) {
        received = try recv_sock.recvFrom(&buf, &src);
        if (received == null) sleepMs(1);
    }
    try std.testing.expect(received != null);
    try std.testing.expectEqualStrings("ping6", buf[0..received.?]);
    try std.testing.expectEqual(Address.Family.v6, src.family);
    try std.testing.expectEqualSlices(u8, &loopback6, &src.ip6);
}

test "IPv6 loopback interface index and multicast group" {
    const loopback6 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    try std.testing.expectEqual(@as(?u32, 1), interfaceIndexForIp6(loopback6));
    try std.testing.expectEqual(@as(?u32, null), interfaceIndexForIp6([_]u8{ 0x20, 0x01 } ++ [_]u8{0} ** 14));
    // ff02::ffff:efff:1 embeds the standard IPv4 group 239.255.0.1.
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0xef, 0xff, 0x00, 0x01 },
        &DEFAULT_MULTICAST_GROUP_V6,
    );
}

test "IPv6 multicast delivery on a multicast-capable interface" {
    // Loopback does not route IPv6 multicast on Linux, so pick the first
    // non-loopback interface from /proc/net/if_inet6 and skip the test when
    // the host has none.
    const fd_rc = linux.open("/proc/net/if_inet6", .{ .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.SkipZigTest;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var table: [8192]u8 = undefined;
    const read_rc = linux.read(fd, &table, table.len);
    if (linux.errno(read_rc) != .SUCCESS) return error.SkipZigTest;
    const table_len: usize = @intCast(read_rc);

    var lines = std.mem.splitScalar(u8, table[0..table_len], '\n');
    while (lines.next()) |line| {
        if (line.len < 35) continue;
        var addr: [16]u8 = undefined;
        var i: usize = 0;
        var valid = true;
        while (i < 16) : (i += 1) {
            addr[i] = std.fmt.parseInt(u8, line[i * 2 ..][0..2], 16) catch {
                valid = false;
                break;
            };
        }
        if (!valid) continue;
        const ifindex = std.fmt.parseInt(u32, line[33..35], 16) catch continue;
        if (ifindex == 1) continue; // loopback
        var recv_sock = Socket.open(
            .{ .family = .v6, .ip6 = [_]u8{0} ** 16, .port = 0 },
            .{ .family = .v6, .multicast_group_v6 = DEFAULT_MULTICAST_GROUP_V6, .interface_index = ifindex },
        ) catch continue;
        defer recv_sock.close();

        var storage: linux.sockaddr.storage = undefined;
        var slen: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
        const name_rc = linux.getsockname(recv_sock.fd, @ptrCast(&storage), &slen);
        if (linux.errno(name_rc) != .SUCCESS) continue;
        const bound = fromSockaddr(&storage);

        var send_sock = Socket.open(.{ .family = .v6, .ip6 = addr, .port = 0 }, .{ .family = .v6 }) catch continue;
        defer send_sock.close();
        var dest = bound;
        dest.ip6 = DEFAULT_MULTICAST_GROUP_V6;
        dest.scope_id = ifindex;
        send_sock.sendTo(dest, "mcast6") catch continue;

        var buf: [64]u8 = undefined;
        var src: Address = undefined;
        var received: ?usize = null;
        var attempts: usize = 0;
        while (received == null and attempts < 200) : (attempts += 1) {
            received = try recv_sock.recvFrom(&buf, &src);
            if (received == null) sleepMs(1);
        }
        try std.testing.expect(received != null);
        try std.testing.expectEqualStrings("mcast6", buf[0..received.?]);
        return;
    }
    return error.SkipZigTest;
}
