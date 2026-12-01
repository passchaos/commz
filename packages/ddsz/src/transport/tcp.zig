//! RTPS over TCP transport.
//!
//! DDS implementations that support RTPS over TCP use a stream framing on
//! top of the datagram-oriented RTPS message. Two dialects are implemented:
//!
//! * **CycloneDDS**: the standard 20-byte RTPS header is followed by a
//!   vendor-specific `MSG_LEN` submessage (id 0x81) whose 32-bit body is the
//!   total size of the RTPS message, and then the remaining submessages.
//!
//!   ```text
//!   +--------------------+----------------------+---------------------+
//!   | RTPS header (20 B) | MSG_LEN submsg (8 B) | submessages (n B)   |
//!   +--------------------+----------------------+---------------------+
//!   ```
//!
//! * **FastDDS RTCP**: every frame starts with the 14-byte `RTCP` header
//!   (length, CRC, logical port). A zero logical port marks a transport
//!   control message (bind, open/check logical port, keep-alive); any other
//!   port carries a plain RTPS message addressed to the endpoint registered
//!   under that logical port. See `rtcp.zig` for the control wire format.
//!
//! A connection is bidirectional: replies are written back over the socket
//! the request arrived on, keyed by the peer address. Connections opened by
//! this participant are cached the same way so a discovered peer with a TCP
//! locator does not produce one connection per message. The dialect of an
//! inbound connection is detected from the first four bytes (`RTCP` or
//! `RTPS`), so one participant can serve both kinds of peer.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const transport = @import("socket.zig");
const rtcp = @import("rtcp.zig");
const tls_mod = @import("tls.zig");
const SpinLock = @import("../sync.zig").SpinLock;

pub const Error = error{
    SocketFailed,
    BindFailed,
    ListenFailed,
    ConnectFailed,
    SendFailed,
    FrameTooLarge,
    MalformedFrame,
    OutOfMemory,
} || rtcp.Error;

/// Stream framing used for outbound connections. Inbound framing is detected
/// from the peer's first bytes.
pub const Dialect = enum { cyclone, fastdds };

/// Submessage id used by CycloneDDS for the stream message length.
pub const msg_len_id: u8 = 0x81;
pub const rtps_header_size: usize = 20;
/// RTPS header plus the MSG_LEN submessage header and body.
pub const stream_prefix_size: usize = rtps_header_size + 8;

pub const Config = struct {
    listen_addr: transport.Address,
    max_frame_bytes: usize = 16 * 1024 * 1024,
    dialect: Dialect = .cyclone,
    /// Address advertised in FastDDS bind requests. Defaults to the bind
    /// address when left unspecified.
    local_ip: [4]u8 = .{ 0, 0, 0, 0 },
    local_ip6: ?[16]u8 = null,
    /// Logical ports this participant accepts in FastDDS mode.
    open_ports: []const u16 = &.{},
    /// TLS 1.3 protection. When set, every TCP connection performs a mutual
    /// X.509 handshake before RTPS frames flow.
    tls: ?tls_mod.Config = null,
    /// Print stream frames and control messages to stderr.
    debug: bool = false,
};

/// Per-connection TLS state. Outbound connections are clients; accepted
/// connections are servers.
const TlsState = union(enum) {
    client: *tls_mod.Client,
    server: *tls_mod.Server,

    fn destroy(self: *TlsState, gpa: std.mem.Allocator) void {
        _ = gpa;
        switch (self.*) {
            .client => |client| client.destroy(),
            .server => |server| server.destroy(),
        }
        self.* = undefined;
    }

    fn isEstablished(self: *const TlsState) bool {
        return switch (self.*) {
            .client => |client| client.established != null,
            .server => |server| server.established != null,
        };
    }

    fn receive(self: *TlsState, input: []const u8, out: *std.ArrayList(u8)) !tls_mod.ReceiveResult {
        return switch (self.*) {
            .client => |client| client.receive(input, out),
            .server => |server| server.receive(input, out),
        };
    }

    fn open(self: *TlsState, input: []const u8) !tls_mod.OpenResult {
        return switch (self.*) {
            .client => |client| client.open(input),
            .server => |server| server.open(input),
        };
    }

    fn sealFragment(self: *TlsState, plaintext: []const u8, max_plaintext: usize, out: []u8) !tls_mod.SealFragmentResult {
        return switch (self.*) {
            .client => |client| client.sealFragment(plaintext, max_plaintext, out),
            .server => |server| server.sealFragment(plaintext, max_plaintext, out),
        };
    }
};

pub const Conn = struct {
    fd: i32,
    peer: transport.Address,
    outbound: bool,
    /// A FastDDS bind request was already sent (or not needed because the
    /// peer initiated the connection) on this connection.
    bind_sent: bool = false,
    /// FastDDS logical ports opened for outbound traffic.
    opened_ports: std.ArrayListUnmanaged(u16) = .empty,
    send_mutex: SpinLock = .{},
    rx: std.ArrayListUnmanaged(u8) = .empty,
    /// TLS state; null when the transport is not protected.
    tls: ?TlsState = null,
    /// Ciphertext waiting to be written (handshake output and sealed data).
    tls_out: std.ArrayListUnmanaged(u8) = .empty,
    /// Framed RTPS bytes queued until the handshake completes.
    tls_app_pending: std.ArrayListUnmanaged(u8) = .empty,
    /// Contiguous frame buffer used by the TLS send path.
    tx: std.ArrayListUnmanaged(u8) = .empty,
    tls_established: bool = false,
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

/// Callback invoked for every complete RTPS message received on a stream.
/// The slice is only valid for the duration of the call.
pub const MessageHandler = *const fn (ctx: *anyopaque, data: []const u8, peer: transport.Address) void;

pub const Transport = struct {
    gpa: std.mem.Allocator,
    listener_fd: i32 = -1,
    listen_port: u16 = 0,
    listen_family: transport.Address.Family = .v4,
    dialect: Dialect = .cyclone,
    local_ip: [4]u8 = .{ 0, 0, 0, 0 },
    local_ip6: ?[16]u8 = null,
    /// FastDDS logical ports accepted by this participant.
    open_ports: std.ArrayListUnmanaged(u16) = .empty,
    transaction_counter: u32 = 0,
    debug: bool = false,
    /// Live connections. Closed connections are removed from this list but
    /// stay allocated until `deinit`, so a writer thread that already holds a
    /// `*Conn` never observes freed memory.
    conns: std.ArrayListUnmanaged(*Conn) = .empty,
    all_conns: std.ArrayListUnmanaged(*Conn) = .empty,
    mutex: SpinLock = .{},
    max_frame_bytes: usize = 16 * 1024 * 1024,
    tls_config: ?tls_mod.Config = null,
    scratch: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, config: Config) Error!Transport {
        const listen_addr = config.listen_addr;
        const domain: u32 = if (listen_addr.family == .v6) linux.AF.INET6 else linux.AF.INET;
        const rc = linux.socket(domain, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
        const fd: i32 = @intCast(rc);
        errdefer _ = linux.close(fd);

        const one: c_int = 1;
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int));
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEPORT, std.mem.asBytes(&one), @sizeOf(c_int));

        var storage: linux.sockaddr.storage = undefined;
        const addr_len = transport.writeSockaddr(listen_addr, &storage);
        if (linux.errno(linux.bind(fd, @ptrCast(&storage), addr_len)) != .SUCCESS) {
            return error.BindFailed;
        }
        if (linux.errno(linux.listen(fd, 128)) != .SUCCESS) return error.ListenFailed;

        var bound_storage: linux.sockaddr.storage = undefined;
        var bound_len: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
        if (linux.errno(linux.getsockname(fd, @ptrCast(&bound_storage), &bound_len)) != .SUCCESS) {
            return error.BindFailed;
        }
        const bound = transport.fromSockaddr(&bound_storage);

        var result = Transport{
            .gpa = gpa,
            .listener_fd = fd,
            .listen_port = bound.port,
            .listen_family = bound.family,
            .dialect = config.dialect,
            .local_ip = if (config.local_ip[0] == 0 and config.local_ip[1] == 0 and
                config.local_ip[2] == 0 and config.local_ip[3] == 0)
                listen_addr.ip
            else
                config.local_ip,
            .local_ip6 = config.local_ip6,
            .max_frame_bytes = config.max_frame_bytes,
            .tls_config = config.tls,
            .debug = config.debug,
        };
        for (config.open_ports) |port| {
            try result.open_ports.append(gpa, port);
        }
        return result;
    }

    pub fn deinit(self: *Transport) void {
        self.mutex.lock();
        if (self.listener_fd >= 0) _ = linux.close(self.listener_fd);
        self.listener_fd = -1;
        for (self.all_conns.items) |conn| {
            if (conn.fd >= 0) _ = linux.close(conn.fd);
            conn.rx.deinit(self.gpa);
            conn.opened_ports.deinit(self.gpa);
            conn.tls_out.deinit(self.gpa);
            conn.tls_app_pending.deinit(self.gpa);
            conn.tx.deinit(self.gpa);
            if (conn.tls) |*state| state.destroy(self.gpa);
            self.gpa.destroy(conn);
        }
        self.all_conns.deinit(self.gpa);
        self.conns.deinit(self.gpa);
        self.scratch.deinit(self.gpa);
        self.open_ports.deinit(self.gpa);
        self.mutex.unlock();
    }

    /// Register a logical port accepted in FastDDS mode. Safe to call while
    /// the event loop is running.
    pub fn registerOpenPort(self: *Transport, port: u16) Error!void {
        if (port == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.open_ports.items) |existing| {
            if (existing == port) return;
        }
        try self.open_ports.append(self.gpa, port);
    }

    fn isOpenPort(self: *Transport, port: u16) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.open_ports.items) |existing| {
            if (existing == port) return true;
        }
        return false;
    }

    fn nextTransaction(self: *Transport) [12]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.transaction_counter +%= 1;
        var id = [_]u8{0} ** 12;
        std.mem.writeInt(u32, id[0..4], self.transaction_counter, .little);
        return id;
    }

    pub fn listenerFd(self: *Transport) i32 {
        return self.listener_fd;
    }

    /// Accept every pending inbound connection.
    pub fn acceptAll(self: *Transport) void {
        if (self.listener_fd < 0) return;
        while (true) {
            var storage: linux.sockaddr.storage = undefined;
            var addr_len: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
            const rc = linux.accept4(
                self.listener_fd,
                @ptrCast(&storage),
                &addr_len,
                linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK,
            );
            const err = linux.errno(rc);
            if (err == .AGAIN) return;
            if (err != .SUCCESS) return;
            const fd: i32 = @intCast(rc);
            var peer = transport.fromSockaddr(&storage);
            peer.kind = .tcp;
            _ = self.addConn(fd, peer, false) catch {
                _ = linux.close(fd);
                continue;
            };
        }
    }

    fn addConn(self: *Transport, fd: i32, peer: transport.Address, outbound: bool) !*Conn {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (outbound) {
            // Another thread may have connected to the same peer first.
            for (self.conns.items) |conn| {
                if (!conn.closed.load(.acquire) and conn.peer.eql(peer)) return conn;
            }
        }
        const conn = try self.gpa.create(Conn);
        errdefer self.gpa.destroy(conn);
        conn.* = .{
            .fd = fd,
            .peer = peer,
            .outbound = outbound,
            // Inbound peers send the bind request themselves; replying on
            // the same channel does not need another bind.
            .bind_sent = !outbound,
        };
        if (self.tls_config) |*cfg| {
            conn.tls = if (outbound)
                .{ .client = try tls_mod.Client.create(self.gpa, cfg) }
            else
                .{ .server = try tls_mod.Server.create(self.gpa, cfg) };
            if (self.debug) std.debug.print("tcp tls conn outbound={} peer={f}\n", .{ outbound, peer });
        }
        errdefer {
            conn.tls_out.deinit(self.gpa);
            conn.tls_app_pending.deinit(self.gpa);
            conn.tx.deinit(self.gpa);
            if (conn.tls) |*state| state.destroy(self.gpa);
            conn.tls = null;
        }
        if (conn.tls) |*state| {
            if (outbound) try state.client.start(&conn.tls_out);
        }
        try self.all_conns.append(self.gpa, conn);
        try self.conns.append(self.gpa, conn);
        return conn;
    }

    fn findConnLocked(self: *Transport, peer: transport.Address) ?*Conn {
        for (self.conns.items) |conn| {
            if (!conn.closed.load(.acquire) and conn.peer.eql(peer)) return conn;
        }
        return null;
    }

    pub fn connForFd(self: *Transport, fd: i32) ?*Conn {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.conns.items) |conn| {
            if (conn.fd == fd and !conn.closed.load(.acquire)) return conn;
        }
        return null;
    }

    /// Open the stream connection to `dest` without sending an RTPS frame.
    /// Used by reliable readers to unblock writers that wait for the peer to
    /// dial before sending data.
    pub fn ensureConnection(self: *Transport, dest: transport.Address) void {
        _ = self.connect(dest) catch {};
    }

    /// Send one RTPS message to `dest`, connecting on demand.
    pub fn send(self: *Transport, dest: transport.Address, message: []const u8) Error!void {
        if (message.len < rtps_header_size) return error.MalformedFrame;
        if (!std.mem.eql(u8, message[0..4], "RTPS")) return error.MalformedFrame;
        const conn = self.connect(dest) catch return error.ConnectFailed;
        conn.send_mutex.lock();
        defer conn.send_mutex.unlock();
        if (conn.closed.load(.acquire)) return error.SendFailed;
        if (conn.tls != null) try self.flushTlsLocked(conn);

        switch (self.dialect) {
            .cyclone => try self.sendCyclone(conn, message),
            .fastdds => {
                if (dest.logical_port == 0) {
                    if (self.debug) std.debug.print("tcp send rejected: logical port 0 peer={f}\n", .{dest});
                    return error.MalformedFrame;
                }
                if (!conn.bind_sent) try self.sendBindRequestLocked(conn);
                try self.ensureLogicalPortLocked(conn, dest.logical_port);
                if (self.debug) std.debug.print(
                    "tcp tx RTPS peer={f} logical={d} len={d}\n",
                    .{ dest, dest.logical_port, message.len },
                );
                try self.sendFastDdsData(conn, dest.logical_port, message);
            },
        }
    }

    fn sendCyclone(self: *Transport, conn: *Conn, message: []const u8) Error!void {
        var prefix: [8]u8 = undefined;
        prefix[0] = msg_len_id;
        prefix[1] = 0x01; // little endian, no payload flag
        prefix[2] = 4;
        prefix[3] = 0;
        const total: u32 = @intCast(message.len + 8);
        std.mem.writeInt(u32, prefix[4..8], total, .little);

        var iovecs = [_]std.posix.iovec_const{
            .{ .base = message.ptr, .len = rtps_header_size },
            .{ .base = &prefix, .len = prefix.len },
            .{ .base = message.ptr + rtps_header_size, .len = message.len - rtps_header_size },
        };
        self.sendFrame(conn, &iovecs) catch |err| {
            conn.closed.store(true, .release);
            return err;
        };
    }

    fn sendFastDdsData(self: *Transport, conn: *Conn, logical_port: u16, message: []const u8) Error!void {
        var header_bytes: [rtcp.tcp_header_size]u8 = undefined;
        const header = rtcp.Header{
            .length = @as(u32, @intCast(message.len)) + @as(u32, rtcp.tcp_header_size),
            .crc = rtcp.checksum(message),
            .logical_port = logical_port,
        };
        header.encode(&header_bytes);
        var iovecs = [_]std.posix.iovec_const{
            .{ .base = &header_bytes, .len = header_bytes.len },
            .{ .base = message.ptr, .len = message.len },
        };
        self.sendFrame(conn, &iovecs) catch |err| {
            conn.closed.store(true, .release);
            return err;
        };
    }

    /// Open `port` on an outbound FastDDS connection if it was not opened
    /// already. The caller holds `conn.send_mutex`.
    fn ensureLogicalPortLocked(self: *Transport, conn: *Conn, port: u16) Error!void {
        for (conn.opened_ports.items) |existing| {
            if (existing == port) return;
        }
        try self.sendOpenLogicalPortLocked(conn, port);
        try conn.opened_ports.append(self.gpa, port);
    }

    fn sendOpenLogicalPortLocked(self: *Transport, conn: *Conn, port: u16) Error!void {
        var payload: std.ArrayListUnmanaged(u8) = .empty;
        defer payload.deinit(self.gpa);
        try rtcp.encodeLogicalPort(self.gpa, &payload, port);
        var frame: std.ArrayListUnmanaged(u8) = .empty;
        defer frame.deinit(self.gpa);
        try rtcp.appendControlFrame(
            self.gpa,
            &frame,
            .open_logical_port_request,
            self.nextTransaction(),
            null,
            payload.items,
        );
        self.sendFrame(conn, &.{.{ .base = frame.items.ptr, .len = frame.items.len }}) catch |err| {
            conn.closed.store(true, .release);
            return err;
        };
    }

    fn sendBindRequestLocked(self: *Transport, conn: *Conn) Error!void {
        // FastDDS keys accepted channels by the locator in the bind request.
        // Use the address the kernel picked for this connection so the key
        // matches the address it derives from our advertised locators.
        var address = [_]u8{0} ** 16;
        const kind: i32 = if (self.listen_family == .v6) 8 else 4;
        var local_ip = self.local_ip;
        var local_ip6 = self.local_ip6;
        var storage: linux.sockaddr.storage = undefined;
        var storage_len: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
        if (linux.errno(linux.getsockname(conn.fd, @ptrCast(&storage), &storage_len)) == .SUCCESS) {
            const local = transport.fromSockaddr(&storage);
            if (local.family == .v4) local_ip = local.ip else local_ip6 = local.ip6;
        }
        if (self.listen_family == .v6) {
            if (local_ip6) |ip6| address = ip6;
        } else {
            address[12..16].* = local_ip;
        }
        var payload: std.ArrayListUnmanaged(u8) = .empty;
        defer payload.deinit(self.gpa);
        try rtcp.encodeConnectionRequest(self.gpa, &payload, .{
            .protocol_version = .{ 1, 0 },
            .vendor_id = .{ 0x01, 0x0f },
            .locator = rtcp.Locator.withPorts(kind, self.listen_port, 0, address),
        });
        var frame: std.ArrayListUnmanaged(u8) = .empty;
        defer frame.deinit(self.gpa);
        try rtcp.appendControlFrame(
            self.gpa,
            &frame,
            .bind_request,
            self.nextTransaction(),
            null,
            payload.items,
        );
        self.sendFrame(conn, &.{.{ .base = frame.items.ptr, .len = frame.items.len }}) catch |err| {
            conn.closed.store(true, .release);
            return err;
        };
        conn.bind_sent = true;
    }

    fn connect(self: *Transport, dest: transport.Address) !*Conn {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.findConnLocked(dest)) |conn| return conn;
        }

        const domain: u32 = if (dest.family == .v6) linux.AF.INET6 else linux.AF.INET;
        const rc = linux.socket(domain, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
        const fd: i32 = @intCast(rc);
        errdefer _ = linux.close(fd);

        var storage: linux.sockaddr.storage = undefined;
        const addr_len = transport.writeSockaddr(dest, &storage);
        const connect_rc = linux.connect(fd, @ptrCast(&storage), addr_len);
        const err = linux.errno(connect_rc);
        if (err == .INPROGRESS) {
            var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
            const ready = posix.poll(&fds, 500) catch return error.ConnectFailed;
            if (ready == 0) return error.ConnectFailed;
            var so_error: c_int = 0;
            var so_len: linux.socklen_t = @sizeOf(c_int);
            _ = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&so_error), &so_len);
            if (so_error != 0) return error.ConnectFailed;
        } else if (err != .SUCCESS) {
            return error.ConnectFailed;
        }

        const conn = try self.addConn(fd, dest, true);
        if (conn.fd != fd) {
            // Lost a race with another thread; keep the cached connection.
            _ = linux.close(fd);
        }
        return conn;
    }

    /// Send one framed RTPS/control message. Plain TCP writes the iovecs
    /// directly; TLS builds one contiguous plaintext frame and seals it.
    fn sendFrame(self: *Transport, conn: *Conn, iovecs: []const std.posix.iovec_const) Error!void {
        if (conn.tls == null) return self.sendIov(conn, iovecs);
        conn.tx.clearRetainingCapacity();
        for (iovecs) |vec| try conn.tx.appendSlice(self.gpa, vec.base[0..vec.len]);
        if (self.debug) std.debug.print("tcp tls send plaintext len={d} established={}\n", .{
            conn.tx.items.len,
            conn.tls_established,
        });
        try self.sendTlsPlainLocked(conn, conn.tx.items);
    }

    /// Queue framed bytes until the TLS handshake completes, or seal them now.
    /// The caller holds `conn.send_mutex`.
    fn sendTlsPlainLocked(self: *Transport, conn: *Conn, plaintext: []const u8) Error!void {
        if (!conn.tls_established) {
            try conn.tls_app_pending.appendSlice(self.gpa, plaintext);
            return;
        }
        try self.sealAndSendLocked(conn, plaintext);
    }

    fn sealAndSendLocked(self: *Transport, conn: *Conn, plaintext: []const u8) Error!void {
        const state = if (conn.tls) |*value| value else return error.SendFailed;
        var offset: usize = 0;
        var record: [16 * 1024 + 128]u8 = undefined;
        while (offset < plaintext.len) {
            const result = state.sealFragment(plaintext[offset..], 16 * 1024 - 1, &record) catch
                return error.SendFailed;
            if (result.plaintext_consumed == 0 or result.output_written == 0) return error.SendFailed;
            self.sendIov(conn, &.{.{ .base = &record, .len = result.output_written }}) catch |err| {
                conn.closed.store(true, .release);
                return err;
            };
            offset += result.plaintext_consumed;
        }
    }

    /// Flush handshake output and any queued application frames. The caller
    /// holds `conn.send_mutex`.
    fn flushTlsLocked(self: *Transport, conn: *Conn) Error!void {
        if (conn.tls == null) return;
        if (conn.tls_out.items.len != 0) {
            if (self.debug) std.debug.print("tcp tls tx handshake len={d} first={any}\n", .{
                conn.tls_out.items.len,
                conn.tls_out.items[0..@min(8, conn.tls_out.items.len)],
            });
            self.sendIov(conn, &.{.{ .base = conn.tls_out.items.ptr, .len = conn.tls_out.items.len }}) catch |err| {
                conn.closed.store(true, .release);
                return err;
            };
            conn.tls_out.clearRetainingCapacity();
        }
        if (!conn.tls_established) {
            if (conn.tls) |*state| conn.tls_established = state.isEstablished();
        }
        if (conn.tls_established and conn.tls_app_pending.items.len != 0) {
            try self.sealAndSendLocked(conn, conn.tls_app_pending.items);
            conn.tls_app_pending.clearRetainingCapacity();
        }
    }

    fn flushTlsConn(self: *Transport, conn: *Conn) void {
        conn.send_mutex.lock();
        defer conn.send_mutex.unlock();
        if (conn.closed.load(.acquire)) return;
        self.flushTlsLocked(conn) catch {};
    }

    fn sendIov(self: *Transport, conn: *Conn, iovecs: []const std.posix.iovec_const) Error!void {
        _ = self;
        var first: usize = 0;
        var offset: usize = 0;
        var retries: usize = 0;
        var msg_iov: [8]std.posix.iovec_const = undefined;
        while (first < iovecs.len) {
            // sendmsg takes one contiguous iovec array; rebuild it from the
            // current write position so partial writes do not lose data.
            var n: usize = 0;
            var i = first;
            while (i < iovecs.len and n < msg_iov.len) : (i += 1) {
                const base = iovecs[i].base;
                const len = iovecs[i].len;
                if (i == first and offset != 0) {
                    msg_iov[n] = .{ .base = base + offset, .len = len - offset };
                } else {
                    msg_iov[n] = .{ .base = base, .len = len };
                }
                n += 1;
            }
            var msg = linux.msghdr_const{
                .name = null,
                .namelen = 0,
                .iov = &msg_iov,
                .iovlen = n,
                .control = null,
                .controllen = 0,
                .flags = 0,
            };
            const rc = linux.sendmsg(conn.fd, &msg, linux.MSG.NOSIGNAL);
            const err = linux.errno(rc);
            if (err == .SUCCESS) {
                var written: usize = @intCast(rc);
                if (written == 0) return error.SendFailed;
                while (first < iovecs.len) {
                    const remaining = iovecs[first].len - offset;
                    if (written < remaining) {
                        offset += written;
                        break;
                    }
                    written -= remaining;
                    first += 1;
                    offset = 0;
                }
                retries = 0;
                continue;
            }
            if (err == .AGAIN or err == .NOBUFS) {
                if (retries >= 2000) return error.SendFailed;
                retries += 1;
                var fds = [_]posix.pollfd{.{ .fd = conn.fd, .events = posix.POLL.OUT, .revents = 0 }};
                _ = posix.poll(&fds, 5) catch return error.SendFailed;
                continue;
            }
            return error.SendFailed;
        }
    }

    /// Read complete frames from `conn` and invoke `handler` for each RTPS
    /// message. FastDDS control frames are handled here and never reach the
    /// handler. `ctx` is forwarded unchanged.
    pub fn readAvailable(
        self: *Transport,
        conn: *Conn,
        ctx: *anyopaque,
        handler: MessageHandler,
    ) void {
        while (true) {
            if (conn.closed.load(.acquire)) return;

            // Detect the framing from the first four bytes.
            if (conn.rx.items.len < 4) {
                if (!self.fillInput(conn, 4)) return;
            }
            const is_rtcp = std.mem.eql(u8, conn.rx.items[0..4], "RTCP");
            const header_len: usize = if (is_rtcp) rtcp.tcp_header_size else stream_prefix_size;
            if (conn.rx.items.len < header_len) {
                if (!self.fillInput(conn, header_len)) return;
            }

            var frame_len: usize = undefined;
            if (is_rtcp) {
                const header = rtcp.Header.decode(conn.rx.items[0..rtcp.tcp_header_size]) orelse {
                    self.closeConn(conn);
                    return;
                };
                frame_len = header.length;
                if (frame_len < rtcp.tcp_header_size or frame_len > self.max_frame_bytes) {
                    self.closeConn(conn);
                    return;
                }
                if (conn.rx.items.len < frame_len) {
                    if (!self.fillInput(conn, frame_len)) return;
                }
                const body = conn.rx.items[rtcp.tcp_header_size..frame_len];
                if (self.debug) std.debug.print(
                    "tcp rx RTCP peer={f} logical={d} len={d}\n",
                    .{ conn.peer, header.logical_port, frame_len },
                );
                if (header.logical_port == 0) {
                    self.handleControl(conn, body);
                } else {
                    handler(ctx, body, conn.peer);
                }
            } else {
                frame_len = parseFrameLength(conn.rx.items[0..stream_prefix_size]) orelse {
                    self.closeConn(conn);
                    return;
                };
                if (frame_len < stream_prefix_size or frame_len > self.max_frame_bytes) {
                    self.closeConn(conn);
                    return;
                }
                if (conn.rx.items.len < frame_len) {
                    if (!self.fillInput(conn, frame_len)) return;
                }

                // Strip the MSG_LEN submessage: header + body after the prefix.
                const body_len = frame_len - stream_prefix_size;
                self.scratch.clearRetainingCapacity();
                self.scratch.ensureTotalCapacity(self.gpa, rtps_header_size + body_len) catch {
                    self.closeConn(conn);
                    return;
                };
                self.scratch.appendSliceAssumeCapacity(conn.rx.items[0..rtps_header_size]);
                self.scratch.appendSliceAssumeCapacity(conn.rx.items[stream_prefix_size..frame_len]);
                handler(ctx, self.scratch.items, conn.peer);
            }
            if (conn.closed.load(.acquire)) return;

            const remaining = conn.rx.items.len - frame_len;
            if (remaining != 0) {
                std.mem.copyForwards(u8, conn.rx.items[0..remaining], conn.rx.items[frame_len..]);
            }
            conn.rx.items.len = remaining;
        }
    }

    /// Grow `conn.rx` to `target` plaintext bytes, driving the TLS handshake
    /// or record layer when the connection is protected.
    fn fillInput(self: *Transport, conn: *Conn, target: usize) bool {
        if (conn.tls != null) return self.fillTls(conn, target);
        return self.fillRx(conn, target);
    }

    fn fillTls(self: *Transport, conn: *Conn, target: usize) bool {
        while (conn.rx.items.len < target) {
            var raw: [16 * 1024]u8 = undefined;
            const n = switch (recvSome(conn.fd, &raw)) {
                .bytes => |bytes| bytes,
                .would_block => return false,
                .closed => {
                    self.closeConn(conn);
                    return false;
                },
            };
            if (self.debug) std.debug.print("tcp tls rx len={d} first={any} established={}\n", .{
                n,
                raw[0..@min(8, n)],
                conn.tls_established,
            });
            if (!self.consumeTlsBytes(conn, raw[0..n])) return false;
            self.flushTlsConn(conn);
            if (conn.closed.load(.acquire)) return false;
        }
        return true;
    }

    /// Feed ciphertext into the TLS state, appending decrypted plaintext to
    /// `conn.rx`. Returns false when the connection must be closed.
    fn consumeTlsBytes(self: *Transport, conn: *Conn, input: []const u8) bool {
        const state = if (conn.tls) |*value| value else return false;
        var offset: usize = 0;
        var idle: usize = 0;
        while (offset < input.len) {
            if (!conn.tls_established) {
                const result = state.receive(input[offset..], &conn.tls_out) catch {
                    self.closeConn(conn);
                    return false;
                };
                offset += result.consumed;
                switch (result.event) {
                    .established => conn.tls_established = true,
                    .alert => {
                        self.closeConn(conn);
                        return false;
                    },
                    .progress => {},
                }
                if (result.consumed == 0) {
                    if (result.event == .progress) break;
                    idle += 1;
                    if (idle > 4) break;
                } else {
                    idle = 0;
                }
            } else {
                const result = state.open(input[offset..]) catch {
                    self.closeConn(conn);
                    return false;
                };
                offset += result.consumed;
                if (result.data) |data| {
                    conn.rx.appendSlice(self.gpa, data) catch {
                        self.closeConn(conn);
                        return false;
                    };
                }
                if (result.consumed == 0) {
                    if (result.data == null) break;
                    idle += 1;
                    if (idle > 4) break;
                } else {
                    idle = 0;
                }
            }
        }
        return true;
    }

    /// Grow `conn.rx` to `target` bytes, reading whatever is available.
    /// Returns false when the caller must stop (would block or closed).
    fn fillRx(self: *Transport, conn: *Conn, target: usize) bool {
        const before = conn.rx.items.len;
        conn.rx.ensureTotalCapacity(self.gpa, target) catch {
            self.closeConn(conn);
            return false;
        };
        conn.rx.items.len = target;
        switch (recvSome(conn.fd, conn.rx.items[before..target])) {
            .closed => {
                conn.rx.items.len = before;
                self.closeConn(conn);
                return false;
            },
            .would_block => {
                conn.rx.items.len = before;
                return false;
            },
            .bytes => |n| conn.rx.items.len = before + n,
        }
        return conn.rx.items.len >= target;
    }

    fn handleControl(self: *Transport, conn: *Conn, body: []const u8) void {
        const control = rtcp.parseControl(body) orelse return;
        if (self.debug) std.debug.print(
            "tcp control kind={s} response={?} payload={d}\n",
            .{ @tagName(control.header.kind), control.response, control.payload.len },
        );
        switch (control.header.kind) {
            .bind_request => {
                var address = [_]u8{0} ** 16;
                const kind: i32 = if (self.listen_family == .v6) 8 else 4;
                if (self.listen_family == .v6) {
                    if (self.local_ip6) |ip6| address = ip6;
                } else {
                    address[12..16].* = self.local_ip;
                }
                var payload: std.ArrayListUnmanaged(u8) = .empty;
                defer payload.deinit(self.gpa);
                rtcp.encodeBindConnectionResponse(self.gpa, &payload, rtcp.Locator.withPorts(
                    kind,
                    self.listen_port,
                    0,
                    address,
                )) catch return;
                self.sendControl(conn, .bind_response, control.header.transaction, .ok, payload.items);
            },
            .open_logical_port_request => {
                const port = rtcp.decodeLogicalPort(control.payload) catch {
                    self.sendControl(conn, .open_logical_port_response, control.header.transaction, .bad_request, &.{});
                    return;
                };
                const code: rtcp.ResponseCode = if (self.isOpenPort(port)) .ok else .invalid_port;
                self.sendControl(conn, .open_logical_port_response, control.header.transaction, code, &.{});
            },
            .check_logical_port_request => {
                var requested: [128]u16 = undefined;
                const ports = rtcp.decodePortList(control.payload, &requested) catch {
                    self.sendControl(conn, .check_logical_port_response, control.header.transaction, .bad_request, &.{});
                    return;
                };
                var available: [128]u16 = undefined;
                var count: usize = 0;
                for (ports) |port| {
                    if (port != 0 and self.isOpenPort(port)) {
                        available[count] = port;
                        count += 1;
                    }
                }
                var payload: std.ArrayListUnmanaged(u8) = .empty;
                defer payload.deinit(self.gpa);
                rtcp.encodePortList(self.gpa, &payload, available[0..count]) catch return;
                self.sendControl(conn, .check_logical_port_response, control.header.transaction, .ok, payload.items);
            },
            .keep_alive_request => {
                self.sendControl(conn, .keep_alive_response, control.header.transaction, .ok, &.{});
            },
            .logical_port_is_closed_request => {},
            .unbind_connection_request => self.closeConn(conn),
            // Responses to our own requests are informational; there is
            // nothing to confirm because data frames are ordered behind the
            // requests on the same stream.
            .bind_response,
            .open_logical_port_response,
            .check_logical_port_response,
            .keep_alive_response,
            => {},
        }
    }

    fn sendControl(
        self: *Transport,
        conn: *Conn,
        kind: rtcp.Kind,
        transaction: [12]u8,
        response: ?rtcp.ResponseCode,
        payload: []const u8,
    ) void {
        conn.send_mutex.lock();
        defer conn.send_mutex.unlock();
        if (conn.closed.load(.acquire)) return;
        var frame: std.ArrayListUnmanaged(u8) = .empty;
        defer frame.deinit(self.gpa);
        rtcp.appendControlFrame(self.gpa, &frame, kind, transaction, response, payload) catch return;
        self.sendFrame(conn, &.{.{ .base = frame.items.ptr, .len = frame.items.len }}) catch {
            conn.closed.store(true, .release);
        };
    }

    fn closeConn(self: *Transport, conn: *Conn) void {
        // A sender may already have marked the connection closed; in that
        // case only the event thread still has to unlink it, so do not skip
        // the removal below or `reapClosed` would spin on the same entry.
        const already_closed = conn.closed.swap(true, .acq_rel);
        if (!already_closed) {
            if (conn.fd >= 0) {
                _ = linux.close(conn.fd);
                conn.fd = -1;
            }
            conn.rx.deinit(self.gpa);
            conn.rx = .empty;
            conn.opened_ports.deinit(self.gpa);
            conn.opened_ports = .empty;
            conn.tls_out.deinit(self.gpa);
            conn.tls_out = .empty;
            conn.tls_app_pending.deinit(self.gpa);
            conn.tls_app_pending = .empty;
            conn.tx.deinit(self.gpa);
            conn.tx = .empty;
            if (conn.tls) |*state| state.destroy(self.gpa);
            conn.tls = null;
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.conns.items, 0..) |candidate, i| {
            if (candidate == conn) {
                _ = self.conns.swapRemove(i);
                break;
            }
        }
    }

    /// Close and forget connections whose send path or peer reported an
    /// error. Only call from the event-loop thread.
    pub fn reapClosed(self: *Transport) void {
        while (true) {
            var victim: ?*Conn = null;
            self.mutex.lock();
            for (self.conns.items) |conn| {
                if (conn.closed.load(.acquire)) {
                    victim = conn;
                    break;
                }
            }
            self.mutex.unlock();
            const conn = victim orelse return;
            self.closeConn(conn);
        }
    }

    /// Non-blocking convenience for busy-poll loops: accept pending
    /// connections, then read whatever is ready once.
    pub fn pollAndRead(self: *Transport, ctx: *anyopaque, handler: MessageHandler) bool {
        self.acceptAll();
        var fds: [64]posix.pollfd = undefined;
        var n: usize = 0;
        self.mutex.lock();
        for (self.conns.items) |conn| {
            if (conn.fd < 0 or conn.closed.load(.acquire)) continue;
            if (n == fds.len) break;
            fds[n] = .{ .fd = conn.fd, .events = posix.POLL.IN, .revents = 0 };
            n += 1;
        }
        self.mutex.unlock();
        if (n == 0) return false;
        const ready = posix.poll(fds[0..n], 0) catch return false;
        if (ready == 0) return false;
        var got = false;
        for (fds[0..n]) |fd| {
            if ((fd.revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) == 0) continue;
            const conn = self.connForFd(fd.fd) orelse continue;
            self.readAvailable(conn, ctx, handler);
            got = true;
        }
        self.reapClosed();
        return got;
    }

    pub fn appendPollFds(self: *Transport, list: *std.ArrayListUnmanaged(posix.pollfd)) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.listener_fd >= 0) {
            try list.append(self.gpa, .{ .fd = self.listener_fd, .events = posix.POLL.IN, .revents = 0 });
        }
        for (self.conns.items) |conn| {
            if (conn.fd < 0 or conn.closed.load(.acquire)) continue;
            try list.append(self.gpa, .{ .fd = conn.fd, .events = posix.POLL.IN, .revents = 0 });
        }
    }

    pub fn liveConnectionCount(self: *Transport) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.conns.items.len;
    }
};

const RecvResult = union(enum) {
    bytes: usize,
    would_block,
    closed,
};

fn recvSome(fd: i32, buf: []u8) RecvResult {
    if (buf.len == 0) return .{ .bytes = 0 };
    const rc = linux.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
    const err = linux.errno(rc);
    if (err == .SUCCESS) {
        const n: usize = @intCast(rc);
        if (n == 0) return .closed;
        return .{ .bytes = n };
    }
    if (err == .AGAIN or err == .INTR) return .would_block;
    return .closed;
}

/// Parse the MSG_LEN prefix of a stream frame. Returns the total RTPS
/// message size, or null when the prefix is not a valid MSG_LEN frame.
pub fn parseFrameLength(prefix: []const u8) ?usize {
    if (prefix.len < stream_prefix_size) return null;
    if (!std.mem.eql(u8, prefix[0..4], "RTPS")) return null;
    if (prefix[rtps_header_size] != msg_len_id) return null;
    const flags = prefix[rtps_header_size + 1];
    const endian: std.builtin.Endian = if ((flags & 0x01) != 0) .little else .big;
    const octets = std.mem.readInt(u16, prefix[rtps_header_size + 2 ..][0..2], endian);
    if (octets != 4) return null;
    return std.mem.readInt(u32, prefix[rtps_header_size + 4 ..][0..4], endian);
}

test "TCP stream framing round trip" {
    const rtps = [_]u8{ 'R', 'T', 'P', 'S', 2, 5, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0x15, 0x05, 0x08, 0x00, 1, 2, 3, 4, 5, 6, 7, 8 };
    var prefix: [stream_prefix_size]u8 = undefined;
    @memcpy(prefix[0..rtps_header_size], rtps[0..rtps_header_size]);
    prefix[rtps_header_size] = msg_len_id;
    prefix[rtps_header_size + 1] = 0x01;
    prefix[rtps_header_size + 2] = 4;
    prefix[rtps_header_size + 3] = 0;
    std.mem.writeInt(u32, prefix[rtps_header_size + 4 ..][0..4], @intCast(rtps.len + 8), .little);
    try std.testing.expectEqual(@as(?usize, rtps.len + 8), parseFrameLength(&prefix));
    prefix[rtps_header_size] = 0x82;
    try std.testing.expectEqual(@as(?usize, null), parseFrameLength(&prefix));
}

test "TCP transport sends and receives a framed message" {
    const gpa = std.testing.allocator;
    var server = try Transport.init(gpa, .{
        .listen_addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .max_frame_bytes = 1024 * 1024,
    });
    defer server.deinit();
    try std.testing.expect(server.listen_port != 0);

    var client = try Transport.init(gpa, .{
        .listen_addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .max_frame_bytes = 1024 * 1024,
    });
    defer client.deinit();

    const rtps = [_]u8{ 'R', 'T', 'P', 'S', 2, 5, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0x15, 0x05, 0x08, 0x00, 1, 2, 3, 4, 5, 6, 7, 8 };
    try client.send(.{ .ip = .{ 127, 0, 0, 1 }, .port = server.listen_port }, &rtps);

    const Ctx = struct {
        seen: usize = 0,
        fn onMessage(ctx: *anyopaque, data: []const u8, peer: transport.Address) void {
            _ = peer;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, data, &rtps)) self.seen += 1;
        }
    };
    var ctx = Ctx{};
    var attempts: usize = 0;
    while (ctx.seen == 0 and attempts < 40) : (attempts += 1) {
        var fds: std.ArrayListUnmanaged(posix.pollfd) = .empty;
        defer fds.deinit(gpa);
        try server.appendPollFds(&fds);
        if (fds.items.len == 0) break;
        _ = try posix.poll(fds.items, 50);
        for (fds.items) |fd| {
            if ((fd.revents & posix.POLL.IN) == 0) continue;
            if (fd.fd == server.listenerFd()) {
                server.acceptAll();
            } else if (server.connForFd(fd.fd)) |conn| {
                server.readAvailable(conn, &ctx, Ctx.onMessage);
            }
        }
        server.reapClosed();
    }
    try std.testing.expectEqual(@as(usize, 1), ctx.seen);
}

test "TCP FastDDS dialect binds, opens a logical port and delivers data" {
    const gpa = std.testing.allocator;
    var server = try Transport.init(gpa, .{
        .listen_addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .max_frame_bytes = 1024 * 1024,
        .dialect = .fastdds,
        .local_ip = .{ 127, 0, 0, 1 },
        .open_ports = &.{14911},
    });
    defer server.deinit();
    try std.testing.expect(server.listen_port != 0);

    var client = try Transport.init(gpa, .{
        .listen_addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .max_frame_bytes = 1024 * 1024,
        .dialect = .fastdds,
        .local_ip = .{ 127, 0, 0, 1 },
    });
    defer client.deinit();

    const rtps = [_]u8{ 'R', 'T', 'P', 'S', 2, 5, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0x15, 0x05, 0x08, 0x00, 9, 8, 7, 6, 5, 4, 3, 2 };
    try client.send(.{
        .family = .v4,
        .kind = .tcp,
        .ip = .{ 127, 0, 0, 1 },
        .port = server.listen_port,
        .logical_port = 14911,
    }, &rtps);

    const Ctx = struct {
        seen: usize = 0,
        fn onMessage(ctx: *anyopaque, data: []const u8, peer: transport.Address) void {
            _ = peer;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, data, &rtps)) self.seen += 1;
        }
    };
    var ctx = Ctx{};
    var attempts: usize = 0;
    while (ctx.seen == 0 and attempts < 40) : (attempts += 1) {
        var fds: std.ArrayListUnmanaged(posix.pollfd) = .empty;
        defer fds.deinit(gpa);
        try server.appendPollFds(&fds);
        if (fds.items.len == 0) break;
        _ = try posix.poll(fds.items, 50);
        for (fds.items) |fd| {
            if ((fd.revents & posix.POLL.IN) == 0) continue;
            if (fd.fd == server.listenerFd()) {
                server.acceptAll();
            } else if (server.connForFd(fd.fd)) |conn| {
                server.readAvailable(conn, &ctx, Ctx.onMessage);
            }
        }
        server.reapClosed();
    }
    try std.testing.expectEqual(@as(usize, 1), ctx.seen);
    try std.testing.expect(server.isOpenPort(14911));
    try std.testing.expect(!server.isOpenPort(14910));
}
