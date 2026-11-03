//! UDP socket adapter shared by mDNS and SSDP discovery.
//!
//! The socket wrapper owns a descriptor, supports multicast join/loop/TTL and
//! bounded receive timeouts. Discovery-specific packet codecs live in their
//! respective modules.

const std = @import("std");
const posix = std.posix;

pub const UdpSocket = struct {
    fd: std.posix.fd_t,

    pub fn open(bind_address: [4]u8, bind_port: u16) !UdpSocket {
        const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM | std.posix.SOCK.CLOEXEC, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);

        var enable: c_int = 1;
        if (std.c.setsockopt(fd, std.posix.system.SOL.SOCKET, 2, &enable, @sizeOf(c_int)) != 0) {
            return error.SocketOptionFailed;
        }
        var address = sockaddrFor(bind_address, bind_port);
        if (std.c.bind(fd, @ptrCast(&address), @sizeOf(std.posix.system.sockaddr.in)) != 0) {
            return error.BindFailed;
        }
        return .{ .fd = @intCast(fd) };
    }

    pub fn deinit(self: *UdpSocket) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    pub fn localPort(self: *const UdpSocket) !u16 {
        var address: std.posix.system.sockaddr.in = .{ .port = 0, .addr = 0 };
        var length: std.posix.system.socklen_t = @sizeOf(std.posix.system.sockaddr.in);
        if (std.c.getsockname(self.fd, @ptrCast(&address), &length) != 0) return error.SocketOptionFailed;
        return std.mem.bigToNative(u16, address.port);
    }

    pub fn joinMulticast(self: *UdpSocket, group: [4]u8, interface_address: [4]u8) !void {
        const Membership = extern struct {
            multiaddr: u32,
            interface: u32,
        };
        var membership = Membership{
            .multiaddr = std.mem.nativeToBig(u32, addressValue(group)),
            .interface = std.mem.nativeToBig(u32, addressValue(interface_address)),
        };
        // IPPROTO_IP = 0, IP_ADD_MEMBERSHIP = 12.
        if (std.c.setsockopt(self.fd, 0, 12, &membership, @sizeOf(Membership)) != 0) {
            return error.SocketOptionFailed;
        }
    }

    pub fn setReceiveTimeout(self: *UdpSocket, timeout_ms: u64) !void {
        var timeout = std.c.timeval{
            .sec = @intCast(timeout_ms / 1000),
            .usec = @intCast((timeout_ms % 1000) * 1000),
        };
        // SO_RCVTIMEO = 20.
        if (std.c.setsockopt(self.fd, std.posix.system.SOL.SOCKET, 20, &timeout, @sizeOf(std.c.timeval)) != 0) {
            return error.SocketOptionFailed;
        }
    }

    pub fn setMulticastLoop(self: *UdpSocket, enabled: bool) !void {
        var value: c_int = if (enabled) 1 else 0;
        // IPPROTO_IP = 0, IP_MULTICAST_LOOP = 34.
        if (std.c.setsockopt(self.fd, 0, 34, &value, @sizeOf(c_int)) != 0) {
            return error.SocketOptionFailed;
        }
    }

    pub fn setMulticastTtl(self: *UdpSocket, ttl: c_int) !void {
        var value = ttl;
        // IPPROTO_IP = 0, IP_MULTICAST_TTL = 33.
        if (std.c.setsockopt(self.fd, 0, 33, &value, @sizeOf(c_int)) != 0) {
            return error.SocketOptionFailed;
        }
    }

    pub fn sendTo(self: *UdpSocket, dest: [4]u8, dest_port: u16, bytes: []const u8) !void {
        var address = sockaddrFor(dest, dest_port);
        const rc = std.c.sendto(
            self.fd,
            bytes.ptr,
            bytes.len,
            0,
            @ptrCast(&address),
            @sizeOf(std.posix.system.sockaddr.in),
        );
        if (rc < 0) return error.SendFailed;
    }

    pub const Received = struct {
        data: []u8,
        address: [4]u8,
        port: u16,
    };

    pub fn receive(self: *UdpSocket, buffer: []u8) !?Received {
        var address: std.posix.system.sockaddr.in = .{ .port = 0, .addr = 0 };
        var length: std.posix.system.socklen_t = @sizeOf(std.posix.system.sockaddr.in);
        const rc = std.c.recvfrom(
            self.fd,
            buffer.ptr,
            buffer.len,
            0,
            @ptrCast(&address),
            &length,
        );
        if (rc < 0) {
            return switch (std.posix.errno(rc)) {
                .AGAIN => null,
                else => error.ReceiveFailed,
            };
        }
        if (rc == 0) return null;
        return .{
            .data = buffer[0..@intCast(rc)],
            .address = addressBytes(std.mem.bigToNative(u32, address.addr)),
            .port = std.mem.bigToNative(u16, address.port),
        };
    }
};

fn sockaddrFor(address: [4]u8, port_number: u16) std.posix.system.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, port_number),
        .addr = std.mem.nativeToBig(u32, addressValue(address)),
    };
}

fn addressValue(address: [4]u8) u32 {
    return (@as(u32, address[0]) << 24) |
        (@as(u32, address[1]) << 16) |
        (@as(u32, address[2]) << 8) |
        @as(u32, address[3]);
}

fn addressBytes(value: u32) [4]u8 {
    return .{
        @intCast((value >> 24) & 0xFF),
        @intCast((value >> 16) & 0xFF),
        @intCast((value >> 8) & 0xFF),
        @intCast(value & 0xFF),
    };
}
