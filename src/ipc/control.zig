//! Unix-domain-socket control plane with `SCM_RIGHTS` descriptor passing.
//!
//! Only fixed-size, versioned control records cross this socket. Segment data
//! never does: the sender transfers a memfd and the receiver maps it directly.
//! Every received record is bounded and validated before the descriptor is
//! handed to the shared-memory layer.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const abi = @import("../abi.zig");

pub const magic: u32 = 0x434D_5A43; // "CMZC"
pub const version: u16 = 1;
pub const max_path_len: usize = 107;

pub const Kind = enum(u16) {
    offer_segment = 1,
    accept_segment = 2,
    reject = 3,
    heartbeat = 4,
    register = 5,
    unregister = 6,
    lookup = 7,
    lookup_reply = 8,
    shutdown = 9,
    list = 10,
    list_reply = 11,
    /// One arbitrary file descriptor (DMA-BUF, CUDA IPC handle, eventfd, ...)
    /// with a name and a kind tag.
    fd_offer = 12,
};

/// Descriptor kinds carried by `fd_offer`.
pub const FdKind = struct {
    pub const generic: u32 = 0;
    pub const dma_buf: u32 = 1;
    pub const cuda_ipc: u32 = 2;
    pub const eventfd: u32 = 3;
};

pub const Status = struct {
    pub const ok: u32 = 0;
    pub const unsupported: u32 = 1;
    pub const invalid_request: u32 = 2;
    pub const busy: u32 = 3;
    pub const not_found: u32 = 4;
    pub const already_registered: u32 = 5;
};

pub const ControlMessage = extern struct {
    magic: u32 = magic,
    version: u16 = version,
    kind: u16 = @intFromEnum(Kind.offer_segment),
    status: u32 = Status.ok,
    fd_count: u32 = 0,
    segment_id: u32 = 0,
    total_size: u64 = 0,
    block_size: u64 = 0,
    block_count: u64 = 0,
    ring_capacity: u64 = 0,
    generation: u64 = 0,
    /// Fan-out geometry. One/zero keeps the legacy single-ring layout.
    max_subscribers: u32 = 1,
    history_depth: u32 = 0,
    /// Block payload geometry.
    user_header_bytes: u16 = 0,
    payload_alignment: u16 = 8,
    /// Kind tag for `fd_offer` (`FdKind`).
    fd_kind: u32 = 0,
    name: [abi.max_name_len]u8 = [_]u8{0} ** abi.max_name_len,
    _reserved: [8]u8 = [_]u8{0} ** 8,

    pub fn initOffer(name: []const u8, segment_id: u32, layout: abi.Layout, block_size: u64, block_count: u64, ring_capacity: u64, generation: u64) !ControlMessage {
        return initSegmentRecord(.offer_segment, name, segment_id, layout, block_size, block_count, ring_capacity, generation);
    }

    pub fn initRegister(name: []const u8, segment_id: u32, layout: abi.Layout, block_size: u64, block_count: u64, ring_capacity: u64, generation: u64) !ControlMessage {
        return initSegmentRecord(.register, name, segment_id, layout, block_size, block_count, ring_capacity, generation);
    }

    pub fn initFdOffer(name: []const u8, fd_kind: u32) !ControlMessage {
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;
        var message = ControlMessage{};
        message.kind = @intFromEnum(Kind.fd_offer);
        message.fd_count = 1;
        message.fd_kind = fd_kind;
        @memcpy(message.name[0..name.len], name);
        return message;
    }

    pub fn initList() ControlMessage {
        var message = ControlMessage{};
        message.kind = @intFromEnum(Kind.list);
        message.fd_count = 0;
        return message;
    }

    pub fn initLookup(name: []const u8) !ControlMessage {
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;
        var message = ControlMessage{};
        message.kind = @intFromEnum(Kind.lookup);
        message.fd_count = 0;
        @memcpy(message.name[0..name.len], name);
        return message;
    }

    /// Attach fan-out geometry to a segment record. The receiver validates the
    /// layout with the same `max_subscribers`/`history_depth` values.
    pub fn setFanout(self: *ControlMessage, max_subscribers: u32, history_depth: u32) void {
        self.max_subscribers = max_subscribers;
        self.history_depth = history_depth;
    }

    pub fn setPayloadLayout(self: *ControlMessage, user_header_bytes: u16, payload_alignment: u16) void {
        self.user_header_bytes = user_header_bytes;
        self.payload_alignment = payload_alignment;
    }

    pub fn initControl(kind: Kind) ControlMessage {
        var message = ControlMessage{};
        message.kind = @intFromEnum(kind);
        message.fd_count = 0;
        return message;
    }

    fn initSegmentRecord(kind: Kind, name: []const u8, segment_id: u32, layout: abi.Layout, block_size: u64, block_count: u64, ring_capacity: u64, generation: u64) !ControlMessage {
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;
        var message = ControlMessage{};
        message.kind = @intFromEnum(kind);
        message.fd_count = 1;
        message.segment_id = segment_id;
        message.total_size = layout.total_size;
        message.block_size = block_size;
        message.block_count = block_count;
        message.ring_capacity = ring_capacity;
        message.generation = generation;
        @memcpy(message.name[0..name.len], name);
        return message;
    }

    pub fn nameSlice(self: *const ControlMessage) []const u8 {
        const len = std.mem.indexOfScalar(u8, &self.name, 0) orelse self.name.len;
        return self.name[0..len];
    }

    pub fn validate(self: *const ControlMessage) !void {
        if (self.magic != magic) return error.InvalidMagic;
        if (self.version != version) return error.VersionMismatch;
        const kind = std.enums.fromInt(Kind, self.kind) orelse return error.InvalidKind;
        if (self.fd_count > 1) return error.TooManyDescriptors;

        // Control records that do not carry segment metadata may use an empty
        // name; all segment records require one.
        const carries_segment = switch (kind) {
            .offer_segment, .register, .lookup_reply => true,
            else => false,
        };
        const carries_fd = carries_segment or kind == .fd_offer;
        const needs_name = carries_segment or kind == .lookup or kind == .unregister or kind == .fd_offer;
        if (needs_name and self.nameSlice().len == 0) return error.InvalidName;

        if (kind == .lookup_reply and self.status == Status.not_found) {
            if (self.fd_count != 0) return error.UnexpectedDescriptor;
            return;
        }
        if (carries_fd and self.fd_count != 1) return error.MissingDescriptor;
        if (!carries_fd and self.fd_count != 0) return error.UnexpectedDescriptor;
        if (carries_segment) {
            const layout = abi.Layout.compute(
                self.block_size,
                self.block_count,
                self.ring_capacity,
                self.max_subscribers,
                self.history_depth,
                self.user_header_bytes,
                self.payload_alignment,
                std.heap.page_size_min,
            ) catch return error.InvalidLayout;
            if (layout.total_size != self.total_size) return error.InvalidLayout;
        }
    }
};

pub const Offer = struct {
    message: ControlMessage,
    fd: posix.fd_t,

    pub fn name(self: *const Offer) []const u8 {
        return self.message.nameSlice();
    }

    pub fn fdKind(self: *const Offer) u32 {
        return self.message.fd_kind;
    }

    pub fn close(self: *Offer) void {
        _ = std.c.close(self.fd);
        self.fd = -1;
    }
};

const cmsg_align = @alignOf(std.posix.system.cmsghdr);
const cmsg_data_offset = std.mem.alignForward(usize, @sizeOf(std.posix.system.cmsghdr), cmsg_align);
const cmsg_space = std.mem.alignForward(usize, cmsg_data_offset + @sizeOf(posix.fd_t), cmsg_align);

pub const PeerCred = extern struct {
    pid: i32,
    uid: u32,
    gid: u32,
};

fn peerCredLinux(fd: posix.fd_t) !PeerCred {
    var cred: PeerCred = undefined;
    var len: std.c.socklen_t = @sizeOf(PeerCred);
    const rc = std.c.getsockopt(
        fd,
        @intCast(std.c.SOL.SOCKET),
        @intCast(std.os.linux.SO.PEERCRED),
        @ptrCast(&cred),
        &len,
    );
    if (rc != 0 or len < @sizeOf(PeerCred)) return error.PeerCredFailed;
    return cred;
}

pub const Connection = struct {
    fd: posix.fd_t,

    pub fn close(self: *Connection) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    /// Send one control record, optionally attaching one descriptor.
    pub fn send(self: *Connection, message: ControlMessage, descriptor: ?posix.fd_t) !void {
        var iovec = [_]posix.iovec_const{.{
            .base = @ptrCast(&message),
            .len = @sizeOf(ControlMessage),
        }};
        var control: [cmsg_space]u8 align(cmsg_align) = undefined;
        var header: std.posix.system.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iovec,
            .iovlen = iovec.len,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };

        if (descriptor) |fd| {
            @memset(&control, 0);
            const cmsg: *std.posix.system.cmsghdr = @ptrCast(@alignCast(&control));
            cmsg.* = .{
                .len = cmsg_data_offset + @sizeOf(posix.fd_t),
                .level = std.posix.system.SOL.SOCKET,
                .type = std.posix.system.SCM.RIGHTS,
            };
            const fd_bytes: *posix.fd_t = @ptrCast(@alignCast(control[cmsg_data_offset..].ptr));
            fd_bytes.* = fd;
            header.control = &control;
            header.controllen = cmsg_data_offset + @sizeOf(posix.fd_t);
        }

        const written = std.c.sendmsg(self.fd, &header, 0);
        if (written < 0) return error.SendFailed;
        if (written != @sizeOf(ControlMessage)) return error.ShortWrite;
    }

    /// Receive one control record. Any received descriptor is returned even if
    /// the record itself fails validation; callers must close it on error.
    pub fn receive(self: *Connection) !struct { message: ControlMessage, fd: ?posix.fd_t } {
        var buffer: [@sizeOf(ControlMessage)]u8 align(8) = undefined;
        var iovec = [_]posix.iovec{.{
            .base = buffer[0..].ptr,
            .len = buffer.len,
        }};
        var control: [cmsg_space]u8 align(cmsg_align) = undefined;
        @memset(&control, 0);

        var header: std.posix.system.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iovec,
            .iovlen = iovec.len,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };

        const cmsg_cloexec: u32 = if (builtin.os.tag == .linux) std.posix.system.MSG.CMSG_CLOEXEC else 0;
        const received = std.c.recvmsg(self.fd, &header, cmsg_cloexec);
        if (received < 0) return error.ReceiveFailed;
        if (received != @sizeOf(ControlMessage)) return error.ShortRead;

        var message: ControlMessage = std.mem.bytesToValue(ControlMessage, buffer[0..@sizeOf(ControlMessage)]);
        var received_fd: ?posix.fd_t = null;

        var offset: usize = 0;
        while (offset + @sizeOf(std.posix.system.cmsghdr) <= header.controllen) {
            const cmsg: *const std.posix.system.cmsghdr = @ptrCast(@alignCast(control[offset..].ptr));
            if (cmsg.len < @sizeOf(std.posix.system.cmsghdr) or offset + cmsg.len > header.controllen) {
                if (received_fd) |fd| _ = std.c.close(fd);
                return error.MalformedControlMessage;
            }
            if (cmsg.level == std.posix.system.SOL.SOCKET and cmsg.type == std.posix.system.SCM.RIGHTS) {
                const payload_bytes = cmsg.len - cmsg_data_offset;
                if (payload_bytes < @sizeOf(posix.fd_t) or payload_bytes % @sizeOf(posix.fd_t) != 0) {
                    if (received_fd) |fd| _ = std.c.close(fd);
                    return error.MalformedControlMessage;
                }
                const fd_count = payload_bytes / @sizeOf(posix.fd_t);
                var index: usize = 0;
                while (index < fd_count) : (index += 1) {
                    const slot: *const posix.fd_t = @ptrCast(@alignCast(control[offset + cmsg_data_offset + index * @sizeOf(posix.fd_t) ..].ptr));
                    if (received_fd == null and index == 0) {
                        received_fd = slot.*;
                    } else {
                        // Extra descriptors are never accepted; close them so
                        // a hostile sender cannot leak our fd table.
                        _ = std.c.close(slot.*);
                    }
                }
            }
            offset += std.mem.alignForward(usize, cmsg.len, cmsg_align);
        }

        if (header.flags & std.posix.system.MSG.CTRUNC != 0) {
            if (received_fd) |fd| _ = std.c.close(fd);
            return error.ControlTruncated;
        }

        message.validate() catch |err| {
            if (received_fd) |fd| _ = std.c.close(fd);
            return err;
        };
        if (message.fd_count == 0 and received_fd != null) {
            _ = std.c.close(received_fd.?);
            return error.UnexpectedDescriptor;
        }
        if (message.fd_count == 1 and received_fd == null) return error.MissingDescriptor;

        return .{ .message = message, .fd = received_fd };
    }

    /// Send an arbitrary descriptor with a name and a kind tag. The receiver
    /// must use `receiveFdOffer`; the descriptor is duplicated into the peer
    /// process by `SCM_RIGHTS`.
    pub fn sendFdOffer(self: *Connection, name: []const u8, fd_kind: u32, descriptor: posix.fd_t) !void {
        const message = try ControlMessage.initFdOffer(name, fd_kind);
        try self.send(message, descriptor);
    }

    /// Receive an `fd_offer`. The caller owns the returned descriptor.
    pub fn receiveFdOffer(self: *Connection) !Offer {
        const result = try self.receive();
        const kind = std.enums.fromInt(Kind, result.message.kind) orelse return error.InvalidKind;
        if (kind != .fd_offer) return error.InvalidKind;
        const fd = result.fd orelse return error.MissingDescriptor;
        return .{ .message = result.message, .fd = fd };
    }

    pub fn sendOffer(self: *Connection, message: ControlMessage, descriptor: posix.fd_t) !void {
        try message.validate();
        try self.send(message, descriptor);
    }

    /// Peer credentials captured at connect time. Linux uses `SO_PEERCRED`;
    /// other platforms return `UnsupportedPlatform`. The caller decides which
    /// uid/gid/pids are allowed.
    pub fn peerCred(self: *const Connection) !PeerCred {
        if (comptime builtin.os.tag == .linux) return peerCredLinux(self.fd);
        return error.UnsupportedPlatform;
    }

    pub fn receiveOffer(self: *Connection) !Offer {
        const result = try self.receive();
        if (result.message.kind != @intFromEnum(Kind.offer_segment)) {
            if (result.fd) |fd| _ = std.c.close(fd);
            return error.NotAnOffer;
        }
        return .{ .message = result.message, .fd = result.fd.? };
    }
};

pub const Server = struct {
    fd: posix.fd_t,
    path: [max_path_len + 1]u8,
    path_len: usize,

    pub fn init(path: []const u8) !Server {
        if (builtin.os.tag == .windows) return error.UnsupportedPlatform;
        if (path.len == 0 or path.len > max_path_len) return error.InvalidPath;

        var server = Server{
            .fd = -1,
            .path = [_]u8{0} ** (max_path_len + 1),
            .path_len = path.len,
        };
        @memcpy(server.path[0..path.len], path);
        server.path[path.len] = 0;

        const fd = std.c.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);

        var address: std.posix.system.sockaddr.un = .{ .path = undefined };
        @memset(&address.path, 0);
        @memcpy(address.path[0..path.len], path);

        const bind_rc = std.c.bind(fd, @ptrCast(&address), @sizeOf(std.posix.system.sockaddr.un));
        if (bind_rc != 0) {
            // If another server is live, refuse instead of hijacking its path.
            // A connection-refused result means the path is a stale socket.
            if (std.posix.errno(bind_rc) == .ADDRINUSE) {
                var probe = connect(path) catch {
                    _ = std.c.unlink(@ptrCast(&server.path));
                    if (std.c.bind(fd, @ptrCast(&address), @sizeOf(std.posix.system.sockaddr.un)) != 0) {
                        return error.BindFailed;
                    }
                    return finalizeServer(fd, &server);
                };
                probe.close();
                return error.AddressInUse;
            }
            return error.BindFailed;
        }
        return finalizeServer(fd, &server);
    }

    fn finalizeServer(fd: posix.fd_t, server: *Server) !Server {
        if (std.c.listen(fd, 128) != 0) {
            _ = std.c.unlink(@ptrCast(&server.path));
            return error.ListenFailed;
        }
        server.fd = fd;
        return server.*;
    }

    pub fn deinit(self: *Server) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        _ = std.c.unlink(@ptrCast(&self.path));
    }

    pub fn accept(self: *Server) !Connection {
        const fd = if (builtin.os.tag == .linux)
            std.c.accept4(self.fd, null, null, posix.SOCK.CLOEXEC)
        else blk: {
            const client = std.c.accept(self.fd, null, null);
            if (client >= 0) _ = std.c.fcntl(client, @as(c_int, std.c.F.SETFD), @as(c_int, std.c.FD_CLOEXEC));
            break :blk client;
        };
        if (fd < 0) return error.AcceptFailed;
        return .{ .fd = fd };
    }
};

pub fn connect(path: []const u8) !Connection {
    if (builtin.os.tag == .windows) return error.UnsupportedPlatform;
    if (path.len == 0 or path.len > max_path_len) return error.InvalidPath;

    const fd = std.c.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = std.c.close(fd);

    var address: std.posix.system.sockaddr.un = .{ .path = undefined };
    @memset(&address.path, 0);
    @memcpy(address.path[0..path.len], path);
    if (std.c.connect(fd, @ptrCast(&address), @sizeOf(std.posix.system.sockaddr.un)) != 0) {
        return error.ConnectFailed;
    }
    return .{ .fd = fd };
}

pub fn socketPair() ![2]Connection {
    var fds: [2]posix.fd_t = undefined;
    if (std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0, &fds) != 0) {
        return error.SocketPairFailed;
    }
    return .{ .{ .fd = fds[0] }, .{ .fd = fds[1] } };
}

test "control: message validation rejects hostile records" {
    var good = ControlMessage{};
    good.kind = @intFromEnum(Kind.heartbeat);
    good.fd_count = 0;
    @memcpy(good.name[0..4], "name");
    try good.validate();

    var bad_magic = good;
    bad_magic.magic = 0;
    try std.testing.expectError(error.InvalidMagic, bad_magic.validate());

    var bad_kind = good;
    bad_kind.kind = 999;
    try std.testing.expectError(error.InvalidKind, bad_kind.validate());

    var too_many = good;
    too_many.fd_count = 2;
    try std.testing.expectError(error.TooManyDescriptors, too_many.validate());

    var missing_fd = good;
    missing_fd.kind = @intFromEnum(Kind.offer_segment);
    missing_fd.fd_count = 0;
    try std.testing.expectError(error.MissingDescriptor, missing_fd.validate());

    var bad_layout = good;
    bad_layout.kind = @intFromEnum(Kind.offer_segment);
    bad_layout.fd_count = 1;
    bad_layout.block_size = 4096;
    bad_layout.block_count = 16;
    bad_layout.ring_capacity = 3;
    try std.testing.expectError(error.InvalidLayout, bad_layout.validate());
}

test "control: descriptor passing over a socket pair" {
    var pair = try socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }

    const memfd = try posix.memfd_create("commz-control-test", posix.MFD.CLOEXEC);
    defer _ = std.c.close(memfd);

    const layout = try abi.Layout.compute(1024, 8, 4, 1, 0, 0, 8, std.heap.page_size_min);
    const message = try ControlMessage.initOffer("seg", 7, layout, 1024, 8, 4, 11);
    try pair[0].sendOffer(message, memfd);

    var offer = try pair[1].receiveOffer();
    defer offer.close();
    try std.testing.expectEqual(@as(u32, 7), offer.message.segment_id);
    try std.testing.expectEqualStrings("seg", offer.name());
    try std.testing.expect(offer.fd >= 0);
}

test "control: fd offer transfers an arbitrary descriptor" {
    var pair = try socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }

    const fd = try posix.memfd_create("commz-fd-offer", posix.MFD.CLOEXEC);
    defer _ = std.c.close(fd);
    if (std.c.ftruncate(fd, 4096) != 0) return error.TruncateFailed;
    const payload = "hello";
    if (std.c.pwrite(fd, payload.ptr, payload.len, 0) != payload.len) return error.WriteFailed;

    try pair[0].sendFdOffer("graphics/dmabuf", FdKind.dma_buf, fd);
    var offer = try pair[1].receiveFdOffer();
    defer offer.close();
    try std.testing.expectEqualStrings("graphics/dmabuf", offer.name());
    try std.testing.expectEqual(FdKind.dma_buf, offer.fdKind());

    var buffer: [payload.len]u8 = undefined;
    const read_count = std.c.pread(offer.fd, &buffer, buffer.len, 0);
    try std.testing.expectEqual(@as(isize, payload.len), read_count);
    try std.testing.expectEqualStrings(payload, &buffer);
}

test "control: peer credentials identify the socket peer" {
    var pair = try socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }

    const cred = try pair[0].peerCred();
    try std.testing.expectEqual(@as(i32, @intCast(std.c.getpid())), cred.pid);
    try std.testing.expectEqual(@as(u32, @intCast(std.c.getuid())), cred.uid);
}

test "control: fd offer validation requires exactly one descriptor" {
    var message = try ControlMessage.initFdOffer("fd/test", FdKind.generic);
    try message.validate();
    message.fd_count = 0;
    try std.testing.expectError(error.MissingDescriptor, message.validate());
    message.fd_count = 2;
    try std.testing.expectError(error.TooManyDescriptors, message.validate());

    var plain = ControlMessage.initControl(.heartbeat);
    plain.fd_count = 1;
    try std.testing.expectError(error.UnexpectedDescriptor, plain.validate());
}
