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
const qos_mod = @import("../core/qos.zig");
const platform = @import("../platform.zig");

pub const magic: u32 = 0x434D_5A43; // "CMZC"
pub const version: u16 = 2;
pub const max_path_len: usize = 107;
/// Maximum descriptors carried by one `SCM_RIGHTS` control message. The
/// receive buffer is sized for this many so a hostile sender cannot force
/// `MSG_CTRUNC` until it exceeds the protocol limit.
pub const max_fds: usize = 8;
/// Default total receive/send budget for blocking control operations.
pub const default_timeout_ns: u64 = 5 * std.time.ns_per_s;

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
    /// Creator QoS. Segment records carry it so attached publishers use the
    /// same history/overflow/durability policy instead of local defaults.
    qos_reliability: u8 = @intFromEnum(qos_mod.Reliability.reliable),
    qos_history: u8 = @intFromEnum(qos_mod.History.keep_last),
    qos_durability: u8 = @intFromEnum(qos_mod.Durability.@"volatile"),
    qos_liveliness: u8 = @intFromEnum(qos_mod.Liveliness.automatic),
    qos_overflow: u8 = @intFromEnum(qos_mod.OverflowPolicy.drop_oldest),
    _pad_qos: [3]u8 = [_]u8{0} ** 3,
    qos_depth: u32 = 16,
    deadline_ns: u64 = 0,
    lifespan_ns: u64 = 0,
    lease_ns: u64 = 0,
    name: [abi.max_name_len]u8 = [_]u8{0} ** abi.max_name_len,
    _reserved: [8]u8 = [_]u8{0} ** 8,

    /// Copy a QoS value into the control record.
    pub fn setQos(self: *ControlMessage, qos: qos_mod.Qos) void {
        self.qos_reliability = @intFromEnum(qos.reliability);
        self.qos_history = @intFromEnum(qos.history);
        self.qos_durability = @intFromEnum(qos.durability);
        self.qos_liveliness = @intFromEnum(qos.liveliness);
        self.qos_overflow = @intFromEnum(qos.overflow);
        self.qos_depth = qos.depth;
        self.deadline_ns = qos.deadline_ns orelse 0;
        self.lifespan_ns = qos.lifespan_ns orelse 0;
        self.lease_ns = qos.liveliness_lease_ns orelse 0;
    }

    pub fn qosValue(self: *const ControlMessage) !qos_mod.Qos {
        const qos = qos_mod.Qos{
            .reliability = std.enums.fromInt(qos_mod.Reliability, self.qos_reliability) orelse
                return error.InvalidQos,
            .history = std.enums.fromInt(qos_mod.History, self.qos_history) orelse
                return error.InvalidQos,
            .durability = std.enums.fromInt(qos_mod.Durability, self.qos_durability) orelse
                return error.InvalidQos,
            .liveliness = std.enums.fromInt(qos_mod.Liveliness, self.qos_liveliness) orelse
                return error.InvalidQos,
            .overflow = std.enums.fromInt(qos_mod.OverflowPolicy, self.qos_overflow) orelse
                return error.InvalidQos,
            .depth = self.qos_depth,
            .deadline_ns = if (self.deadline_ns != 0) self.deadline_ns else null,
            .lifespan_ns = if (self.lifespan_ns != 0) self.lifespan_ns else null,
            .liveliness_lease_ns = if (self.lease_ns != 0) self.lease_ns else null,
        };
        try qos.validate();
        return qos;
    }

    pub fn initOffer(name: []const u8, segment_id: u32, layout: abi.Layout, block_size: u64, block_count: u64, ring_capacity: u64, generation: u64) !ControlMessage {
        return initSegmentRecord(.offer_segment, name, segment_id, layout, block_size, block_count, ring_capacity, generation);
    }

    pub fn initRegister(name: []const u8, segment_id: u32, layout: abi.Layout, block_size: u64, block_count: u64, ring_capacity: u64, generation: u64) !ControlMessage {
        return initSegmentRecord(.register, name, segment_id, layout, block_size, block_count, ring_capacity, generation);
    }

    pub fn initFdOffer(name: []const u8, fd_kind: u32) !ControlMessage {
        return initFdOffers(name, fd_kind, 1);
    }

    pub fn initFdOffers(name: []const u8, fd_kind: u32, fd_count: usize) !ControlMessage {
        if (name.len == 0 or name.len > abi.max_name_len) return error.InvalidName;
        if (fd_count == 0 or fd_count > max_fds) return error.InvalidFdCount;
        var message = ControlMessage{};
        message.kind = @intFromEnum(Kind.fd_offer);
        message.fd_count = @intCast(fd_count);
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
        if (self.fd_count > max_fds) return error.TooManyDescriptors;

        // Control records that do not carry segment metadata may use an empty
        // name; all segment records require one.
        const carries_segment = switch (kind) {
            .offer_segment, .register, .lookup_reply => true,
            else => false,
        };
        const needs_name = carries_segment or kind == .lookup or kind == .unregister or kind == .fd_offer;
        if (needs_name and self.nameSlice().len == 0) return error.InvalidName;

        if (kind == .lookup_reply and self.status == Status.not_found) {
            if (self.fd_count != 0) return error.UnexpectedDescriptor;
            return;
        }
        if (carries_segment) {
            // A segment record carries exactly one memfd. Generic fd offers
            // use `fd_offer` and may carry up to `max_fds` descriptors.
            if (self.fd_count == 0) return error.MissingDescriptor;
            if (self.fd_count != 1) return error.TooManyDescriptors;
        } else if (kind == .fd_offer) {
            if (self.fd_count == 0) return error.MissingDescriptor;
        } else if (self.fd_count != 0) {
            return error.UnexpectedDescriptor;
        }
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
            _ = self.qosValue() catch return error.InvalidQos;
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
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }
};

/// A received control record and its owned descriptors.
pub const Record = struct {
    message: ControlMessage,
    fds: [max_fds]posix.fd_t = [_]posix.fd_t{-1} ** max_fds,
    fd_count: usize = 0,

    pub fn fdSlice(self: *const Record) []const posix.fd_t {
        return self.fds[0..self.fd_count];
    }

    pub fn firstFd(self: *const Record) ?posix.fd_t {
        return if (self.fd_count > 0) self.fds[0] else null;
    }

    pub fn close(self: *Record) void {
        for (self.fds[0..self.fd_count]) |fd| {
            if (fd >= 0) _ = std.c.close(fd);
        }
        self.fd_count = 0;
    }
};

/// A multi-descriptor `fd_offer` received from a peer.
pub const FdOfferSet = struct {
    message: ControlMessage,
    fds: [max_fds]posix.fd_t = [_]posix.fd_t{-1} ** max_fds,
    fd_count: usize = 0,

    pub fn name(self: *const FdOfferSet) []const u8 {
        return self.message.nameSlice();
    }

    pub fn fdKind(self: *const FdOfferSet) u32 {
        return self.message.fd_kind;
    }

    pub fn fdSlice(self: *const FdOfferSet) []const posix.fd_t {
        return self.fds[0..self.fd_count];
    }

    pub fn close(self: *FdOfferSet) void {
        for (self.fds[0..self.fd_count]) |fd| {
            if (fd >= 0) _ = std.c.close(fd);
        }
        self.fd_count = 0;
    }
};

const cmsg_align = @alignOf(std.posix.system.cmsghdr);
const cmsg_data_offset = std.mem.alignForward(usize, @sizeOf(std.posix.system.cmsghdr), cmsg_align);
/// Receive buffer sized for the protocol maximum so a hostile sender cannot
/// force `MSG_CTRUNC` until it exceeds `max_fds`. Truncated descriptors are
/// parsed and closed before the error is returned.
const cmsg_space = std.mem.alignForward(
    usize,
    cmsg_data_offset + max_fds * @sizeOf(posix.fd_t),
    cmsg_align,
);

/// macOS rejects `SOCK_CLOEXEC` in `socket`/`socketpair`; create the socket
/// first and mark it close-on-exec with fcntl on every platform.
fn setCloexec(fd: posix.fd_t) void {
    _ = std.c.fcntl(fd, @as(c_int, std.c.F.SETFD), @as(c_int, std.c.FD_CLOEXEC));
}

/// A peer that closes while we are sending must not kill this process with
/// SIGPIPE. Linux uses `MSG_NOSIGNAL` per send; Darwin/BSD use a socket option.
fn configureSocket(fd: posix.fd_t) void {
    if (builtin.os.tag != .linux) {
        var one: c_int = 1;
        _ = std.c.setsockopt(
            fd,
            std.c.SOL.SOCKET,
            std.c.SO.NOSIGPIPE,
            @ptrCast(&one),
            @sizeOf(c_int),
        );
    }
    // Bound the blocking first recvmsg. Partial records additionally enforce
    // a total deadline in `Reader` so a byte-at-a-time peer cannot hold a
    // reader forever. Sends are nonblocking (`MSG_DONTWAIT`) and wait with
    // `poll` only when the peer's receive buffer is full, so no send timeout
    // socket option is needed.
    var timeout = std.c.timeval{ .sec = 5, .usec = 0 };
    _ = std.c.setsockopt(
        fd,
        std.c.SOL.SOCKET,
        std.c.SO.RCVTIMEO,
        @ptrCast(&timeout),
        @sizeOf(std.c.timeval),
    );
}

/// Wait until `fd` is writable or the total deadline expires. Used only when
/// a blocking caller hits EAGAIN on a full socket send buffer.
fn waitWritable(fd: posix.fd_t, deadline: u64) !void {
    while (true) {
        const now = platform.monotonicNanos();
        if (now >= deadline) return error.Timeout;
        const left_ns = deadline - now;
        const left_ms = (left_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        const wait_ms: c_int = @intCast(@min(left_ms, @as(u64, std.math.maxInt(c_int))));
        var poll_fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        const ready = posix.poll(&poll_fds, wait_ms) catch return error.SendFailed;
        if (ready == 0) return error.Timeout;
        if (poll_fds[0].revents & posix.POLL.OUT != 0) return;
        if (poll_fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) {
            return error.ConnectionClosed;
        }
    }
}

fn unixStreamSocket() !posix.fd_t {
    const socket_type: u32 = if (builtin.os.tag == .linux)
        posix.SOCK.STREAM | posix.SOCK.CLOEXEC
    else
        posix.SOCK.STREAM;
    const fd = std.c.socket(posix.AF.UNIX, socket_type, 0);
    if (fd < 0) return error.SocketFailed;
    if (builtin.os.tag != .linux) setCloexec(fd);
    configureSocket(fd);
    return fd;
}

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
    /// Send with `MSG_DONTWAIT` so a stalled peer cannot block a poll-driven
    /// server. No socket-level `fcntl` is needed; receive always uses
    /// `MSG_DONTWAIT` in `Reader.tryRead`.
    nonblocking: bool = false,

    pub fn close(self: *Connection) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    pub fn setNonBlocking(self: *Connection) void {
        self.nonblocking = true;
    }

    fn sendFlags() u32 {
        return (if (builtin.os.tag == .linux) std.posix.system.MSG.NOSIGNAL else 0) |
            std.posix.system.MSG.DONTWAIT;
    }

    fn sendBytes(self: *Connection, bytes: []const u8) !void {
        const flags = sendFlags();
        const deadline = platform.monotonicNanos() +| default_timeout_ns;
        var sent: usize = 0;
        while (sent < bytes.len) {
            const written = std.c.send(self.fd, @ptrCast(bytes.ptr + sent), bytes.len - sent, flags);
            if (written < 0) {
                switch (posix.errno(written)) {
                    .INTR => continue,
                    .AGAIN => {
                        if (self.nonblocking) return error.Timeout;
                        try waitWritable(self.fd, deadline);
                        continue;
                    },
                    .TIMEDOUT => return error.Timeout,
                    .PIPE, .CONNRESET, .NOTCONN => return error.ConnectionClosed,
                    else => return error.SendFailed,
                }
            }
            if (written == 0) return error.ConnectionClosed;
            sent += @intCast(written);
        }
    }

    /// Send one control record with zero or more attached descriptors. The
    /// descriptors travel on the first chunk via one `SCM_RIGHTS` cmsg; a
    /// stream socket may split the record, so keep writing until complete.
    pub fn sendFds(self: *Connection, message: ControlMessage, fds: []const posix.fd_t) !void {
        if (fds.len > max_fds) return error.TooManyDescriptors;
        if (fds.len == 0) return self.sendBytes(std.mem.asBytes(&message));

        var control: [cmsg_space]u8 align(cmsg_align) = undefined;
        @memset(&control, 0);
        const cmsg_len = cmsg_data_offset + fds.len * @sizeOf(posix.fd_t);
        const cmsg: *std.posix.system.cmsghdr = @ptrCast(@alignCast(&control));
        cmsg.* = .{
            .len = @intCast(cmsg_len),
            .level = std.posix.system.SOL.SOCKET,
            .type = std.posix.system.SCM.RIGHTS,
        };
        for (fds, 0..) |fd, index| {
            const slot: *posix.fd_t = @ptrCast(@alignCast(control[cmsg_data_offset + index * @sizeOf(posix.fd_t) ..].ptr));
            slot.* = fd;
        }

        const flags = sendFlags();
        const deadline = platform.monotonicNanos() +| default_timeout_ns;
        const total = @sizeOf(ControlMessage);
        const message_bytes: [*]const u8 = @ptrCast(&message);
        var sent: usize = 0;
        var first = true;
        while (sent < total) {
            var iovec = [_]posix.iovec_const{.{
                .base = message_bytes + sent,
                .len = total - sent,
            }};
            var header: std.posix.system.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &iovec,
                .iovlen = iovec.len,
                .control = if (first) &control else null,
                .controllen = if (first) cmsg_len else 0,
                .flags = 0,
            };
            const written = std.c.sendmsg(self.fd, &header, flags);
            if (written < 0) {
                switch (posix.errno(written)) {
                    .INTR => continue,
                    .AGAIN => {
                        if (self.nonblocking) return error.Timeout;
                        try waitWritable(self.fd, deadline);
                        continue;
                    },
                    .TIMEDOUT => return error.Timeout,
                    .PIPE, .CONNRESET, .NOTCONN => return error.ConnectionClosed,
                    else => return error.SendFailed,
                }
            }
            if (written == 0) return error.ConnectionClosed;
            sent += @intCast(written);
            first = false;
        }
    }

    /// Send one control record, optionally attaching one descriptor.
    pub fn send(self: *Connection, message: ControlMessage, descriptor: ?posix.fd_t) !void {
        if (descriptor) |fd| {
            const fds = [_]posix.fd_t{fd};
            return self.sendFds(message, &fds);
        }
        return self.sendFds(message, &.{});
    }

    /// Send several descriptor-free records with one syscall per chunk.
    pub fn sendBatch(self: *Connection, messages: []const ControlMessage) !void {
        const chunk_records = 16;
        var buffer: [chunk_records * @sizeOf(ControlMessage)]u8 = undefined;
        var index: usize = 0;
        while (index < messages.len) {
            const count = @min(chunk_records, messages.len - index);
            var offset: usize = 0;
            for (messages[index .. index + count]) |message| {
                @memcpy(buffer[offset .. offset + @sizeOf(ControlMessage)], std.mem.asBytes(&message));
                offset += @sizeOf(ControlMessage);
            }
            try self.sendBytes(buffer[0..offset]);
            index += count;
        }
    }

    /// Receive one control record and at most one descriptor. Multi-descriptor
    /// records must be received with `receiveFds`/`receiveFdOffers`; this
    /// wrapper rejects and closes them instead of leaking descriptors.
    pub fn receive(self: *Connection) !struct { message: ControlMessage, fd: ?posix.fd_t } {
        var record = try self.receiveFds();
        defer record.close();
        if (record.fd_count > 1) return error.TooManyDescriptors;
        const single: ?posix.fd_t = if (record.fd_count == 1) record.fds[0] else null;
        if (record.fd_count == 1) record.fd_count = 0;
        return .{ .message = record.message, .fd = single };
    }

    /// Receive one control record and all descriptors it carries.
    pub fn receiveFds(self: *Connection) !Record {
        return self.receiveFdsTimeout(default_timeout_ns);
    }

    /// Receive one control record with a total deadline.
    pub fn receiveFdsTimeout(self: *Connection, timeout_ns: u64) !Record {
        var reader = Reader{};
        defer reader.reset();
        const timeout = if (timeout_ns == 0) default_timeout_ns else timeout_ns;
        return reader.read(self, timeout);
    }

    /// Send arbitrary descriptors with a name and a kind tag. The receiver
    /// must use `receiveFdOffers`; descriptors are duplicated into the peer
    /// process by `SCM_RIGHTS`.
    pub fn sendFdOffer(self: *Connection, name: []const u8, fd_kind: u32, descriptor: posix.fd_t) !void {
        const fds = [_]posix.fd_t{descriptor};
        return self.sendFdOffers(name, fd_kind, &fds);
    }

    /// Send up to `max_fds` descriptors in one `fd_offer` record.
    pub fn sendFdOffers(self: *Connection, name: []const u8, fd_kind: u32, fds: []const posix.fd_t) !void {
        const message = try ControlMessage.initFdOffers(name, fd_kind, fds.len);
        try self.sendFds(message, fds);
    }

    /// Receive an `fd_offer`. The caller owns the returned descriptor.
    pub fn receiveFdOffer(self: *Connection) !Offer {
        const result = try self.receive();
        const kind = std.enums.fromInt(Kind, result.message.kind) orelse {
            if (result.fd) |fd| _ = std.c.close(fd);
            return error.InvalidKind;
        };
        if (kind != .fd_offer) {
            if (result.fd) |fd| _ = std.c.close(fd);
            return error.InvalidKind;
        }
        const fd = result.fd orelse return error.MissingDescriptor;
        return .{ .message = result.message, .fd = fd };
    }

    /// Receive an `fd_offer` carrying one or more descriptors.
    pub fn receiveFdOffers(self: *Connection) !FdOfferSet {
        var record = try self.receiveFds();
        defer record.close();
        const kind = std.enums.fromInt(Kind, record.message.kind) orelse return error.InvalidKind;
        if (kind != .fd_offer) return error.InvalidKind;
        if (record.fd_count == 0) return error.MissingDescriptor;
        const set = FdOfferSet{
            .message = record.message,
            .fds = record.fds,
            .fd_count = record.fd_count,
        };
        record.fd_count = 0; // ownership transferred to the returned set
        return set;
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
        const fd = result.fd orelse return error.MissingDescriptor;
        return .{ .message = result.message, .fd = fd };
    }
};

/// Incremental record reader for nonblocking/poll-driven servers.
///
/// A stream socket may split one fixed-size record across reads, and a peer
/// may send one byte every few seconds. `tryRead` never blocks; `read` waits
/// with a single total deadline and closes any descriptors collected on
/// timeout or error.
pub const Reader = struct {
    buffer: [@sizeOf(ControlMessage)]u8 align(8) = undefined,
    bytes: usize = 0,
    fds: [max_fds]posix.fd_t = [_]posix.fd_t{-1} ** max_fds,
    fd_count: usize = 0,
    cmsg_parsed: bool = false,

    pub fn reset(self: *Reader) void {
        for (self.fds[0..self.fd_count]) |fd| {
            if (fd >= 0) _ = std.c.close(fd);
        }
        self.bytes = 0;
        self.fd_count = 0;
        self.cmsg_parsed = false;
    }

    /// Read one complete record if available; returns null on `EAGAIN`.
    pub fn tryRead(self: *Reader, connection: *const Connection) !?Record {
        const total = @sizeOf(ControlMessage);
        while (self.bytes < total) {
            self.readSome(connection, true) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return null,
                else => return err,
            };
        }
        return try self.finishRecord();
    }

    fn readSome(self: *Reader, connection: *const Connection, nonblocking: bool) !void {
        const total = @sizeOf(ControlMessage);
        var control: [cmsg_space]u8 align(cmsg_align) = undefined;
        const parse_control = !self.cmsg_parsed;
        if (parse_control) @memset(&control, 0);
        var iovec = [_]posix.iovec{.{
            .base = self.buffer[self.bytes..].ptr,
            .len = total - self.bytes,
        }};
        var header: std.posix.system.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iovec,
            .iovlen = iovec.len,
            .control = if (parse_control) &control else null,
            .controllen = if (parse_control) control.len else 0,
            .flags = 0,
        };
        var recv_flags: u32 = if (builtin.os.tag == .linux) std.posix.system.MSG.CMSG_CLOEXEC else 0;
        if (nonblocking) recv_flags |= std.posix.system.MSG.DONTWAIT;
        const received = std.c.recvmsg(connection.fd, &header, recv_flags);
        if (received < 0) {
            switch (posix.errno(received)) {
                .INTR => return error.Interrupted,
                .AGAIN => {
                    if (nonblocking) return error.WouldBlock;
                    self.reset();
                    return error.Timeout;
                },
                .PIPE, .CONNRESET, .NOTCONN => {
                    self.reset();
                    return error.ConnectionClosed;
                },
                else => {
                    self.reset();
                    return error.ReceiveFailed;
                },
            }
        }
        if (received == 0) {
            self.reset();
            return error.ConnectionClosed;
        }
        if (parse_control) {
            const truncated = header.flags & std.posix.system.MSG.CTRUNC != 0;
            self.parseControl(control[0..], header.controllen) catch |err| {
                self.reset();
                return if (truncated) error.ControlTruncated else err;
            };
            self.cmsg_parsed = true;
            if (truncated) {
                self.reset();
                return error.ControlTruncated;
            }
        }
        self.bytes += @intCast(received);
    }

    fn finishRecord(self: *Reader) !Record {
        const total = @sizeOf(ControlMessage);
        const message: ControlMessage = std.mem.bytesToValue(ControlMessage, self.buffer[0..total]);
        message.validate() catch |err| {
            self.reset();
            return err;
        };
        if (message.fd_count == 0) {
            if (self.fd_count != 0) {
                self.reset();
                return error.UnexpectedDescriptor;
            }
        } else {
            if (self.fd_count == 0) {
                self.reset();
                return error.MissingDescriptor;
            }
            if (self.fd_count > message.fd_count) {
                self.reset();
                return error.TooManyDescriptors;
            }
            if (self.fd_count < message.fd_count) {
                self.reset();
                return error.MissingDescriptor;
            }
        }
        const record = Record{
            .message = message,
            .fds = self.fds,
            .fd_count = self.fd_count,
        };
        self.bytes = 0;
        self.fd_count = 0;
        self.cmsg_parsed = false;
        return record;
    }

    fn parseControl(self: *Reader, control: []const u8, controllen: usize) !void {
        const limit = @min(controllen, control.len);
        var offset: usize = 0;
        while (offset + @sizeOf(std.posix.system.cmsghdr) <= limit) {
            const cmsg: *const std.posix.system.cmsghdr = @ptrCast(@alignCast(control[offset..].ptr));
            if (cmsg.len < @sizeOf(std.posix.system.cmsghdr) or cmsg.len > limit - offset) {
                return error.MalformedControlMessage;
            }
            if (cmsg.level == std.posix.system.SOL.SOCKET and cmsg.type == std.posix.system.SCM.RIGHTS) {
                if (cmsg.len < cmsg_data_offset) return error.MalformedControlMessage;
                const payload_bytes = cmsg.len - cmsg_data_offset;
                if (payload_bytes < @sizeOf(posix.fd_t) or payload_bytes % @sizeOf(posix.fd_t) != 0) {
                    return error.MalformedControlMessage;
                }
                const count = payload_bytes / @sizeOf(posix.fd_t);
                var index: usize = 0;
                while (index < count) : (index += 1) {
                    const slot: *const posix.fd_t = @ptrCast(@alignCast(control[offset + cmsg_data_offset + index * @sizeOf(posix.fd_t) ..].ptr));
                    const fd = slot.*;
                    if (fd < 0) continue;
                    if (builtin.os.tag != .linux) setCloexec(fd);
                    if (self.fd_count < max_fds) {
                        self.fds[self.fd_count] = fd;
                        self.fd_count += 1;
                    } else {
                        _ = std.c.close(fd);
                    }
                }
            }
            offset += std.mem.alignForward(usize, cmsg.len, cmsg_align);
        }
    }

    /// Blocking path for ordinary request/reply callers. The first chunk uses
    /// one blocking `recvmsg` (the kernel wakes directly, no extra poll); once
    /// a partial record is buffered, the remaining chunks use `poll` with a
    /// total deadline so a byte-at-a-time peer cannot hold the reader forever.
    pub fn readBlocking(self: *Reader, connection: *const Connection) !Record {
        const total = @sizeOf(ControlMessage);
        const deadline = platform.monotonicNanos() +| default_timeout_ns;
        while (self.bytes < total) {
            if (self.bytes == 0) {
                self.readSome(connection, false) catch |err| switch (err) {
                    error.Interrupted => continue,
                    else => return err,
                };
                continue;
            }
            self.readSome(connection, true) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => {
                    const now = platform.monotonicNanos();
                    if (now >= deadline) {
                        self.reset();
                        return error.Timeout;
                    }
                    const left_ns = deadline - now;
                    const left_ms = (left_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
                    const wait_ms: c_int = @intCast(@min(left_ms, @as(u64, std.math.maxInt(c_int))));
                    var poll_fds = [_]posix.pollfd{.{
                        .fd = connection.fd,
                        .events = posix.POLL.IN,
                        .revents = 0,
                    }};
                    const ready = posix.poll(&poll_fds, wait_ms) catch |poll_err| {
                        self.reset();
                        return poll_err;
                    };
                    if (ready == 0) {
                        self.reset();
                        return error.Timeout;
                    }
                    if (poll_fds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) == 0) {
                        self.reset();
                        return error.ReceiveFailed;
                    }
                },
                else => return err,
            };
        }
        return self.finishRecord();
    }

    /// Read one complete record, waiting up to `timeout_ns` in total (null
    /// waits indefinitely). The default timeout uses the blocking first-read
    /// fast path; custom timeouts fall back to nonblocking + `poll`.
    pub fn read(self: *Reader, connection: *const Connection, timeout_ns: ?u64) !Record {
        if (timeout_ns) |timeout| {
            if (timeout == default_timeout_ns) return self.readBlocking(connection);
        }
        const deadline: ?u64 = if (timeout_ns) |timeout| platform.monotonicNanos() +| timeout else null;
        while (true) {
            if (try self.tryRead(connection)) |record| return record;
            var wait_ms: c_int = -1;
            if (deadline) |limit| {
                const now = platform.monotonicNanos();
                if (now >= limit) {
                    self.reset();
                    return error.Timeout;
                }
                const left_ns = limit - now;
                const left_ms = (left_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
                wait_ms = @intCast(@min(left_ms, @as(u64, std.math.maxInt(c_int))));
            }
            var poll_fds = [_]posix.pollfd{.{
                .fd = connection.fd,
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            const ready = posix.poll(&poll_fds, wait_ms) catch |err| {
                self.reset();
                return err;
            };
            if (ready == 0) {
                self.reset();
                return error.Timeout;
            }
            if (poll_fds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) == 0) {
                self.reset();
                return error.ReceiveFailed;
            }
        }
    }
};

const Address = struct {
    storage: std.posix.system.sockaddr.un,
    len: posix.socklen_t,
    abstract: bool,

    fn filesystem(path: []const u8) !Address {
        if (builtin.os.tag == .windows) return error.UnsupportedPlatform;
        if (path.len == 0 or path.len > max_path_len) return error.InvalidPath;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        var address = Address{
            .storage = .{ .path = undefined },
            .len = @sizeOf(std.posix.system.sockaddr.un),
            .abstract = false,
        };
        @memset(&address.storage.path, 0);
        @memcpy(address.storage.path[0..path.len], path);
        return address;
    }

    fn abstractName(name: []const u8) !Address {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        if (name.len == 0 or name.len > max_path_len) return error.InvalidPath;
        var address = Address{
            .storage = .{ .path = undefined },
            .len = 0,
            .abstract = true,
        };
        @memset(&address.storage.path, 0);
        address.storage.path[0] = 0;
        @memcpy(address.storage.path[1 .. 1 + name.len], name);
        address.len = @intCast(@offsetOf(std.posix.system.sockaddr.un, "path") + 1 + name.len);
        return address;
    }
};

/// A stale filesystem socket may be unlinked before rebinding, but a regular
/// file or directory at the same path must never be removed.
fn pathIsSocket(path_z: [*:0]const u8) bool {
    if (builtin.os.tag == .linux) {
        var statx_buf: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            std.os.linux.AT.FDCWD,
            path_z,
            std.os.linux.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true },
            &statx_buf,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) return false;
        return std.os.linux.S.ISSOCK(statx_buf.mode);
    }
    if (builtin.os.tag == .windows) return false;
    var stat_buf: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path_z, &stat_buf, std.c.AT.SYMLINK_NOFOLLOW) != 0) return false;
    return std.c.S.ISSOCK(stat_buf.mode);
}

pub const Server = struct {
    fd: posix.fd_t,
    path: [max_path_len + 1]u8,
    path_len: usize,
    abstract: bool = false,

    pub fn init(path: []const u8) !Server {
        const address = try Address.filesystem(path);
        return initAddress(path, false, address);
    }

    /// Linux abstract-namespace socket: no filesystem entry, no unlink on
    /// close, and the name disappears when the last fd closes.
    pub fn initAbstract(name: []const u8) !Server {
        const address = try Address.abstractName(name);
        return initAddress(name, true, address);
    }

    fn initAddress(name: []const u8, abstract: bool, address: Address) !Server {
        var server = Server{
            .fd = -1,
            .path = [_]u8{0} ** (max_path_len + 1),
            .path_len = name.len,
            .abstract = abstract,
        };
        @memcpy(server.path[0..name.len], name);
        server.path[name.len] = 0;

        const fd = unixStreamSocket() catch return error.SocketFailed;
        errdefer _ = std.c.close(fd);

        const bind_rc = std.c.bind(fd, @ptrCast(&address.storage), address.len);
        if (bind_rc == 0) return finalizeServer(fd, &server);
        if (posix.errno(bind_rc) != .ADDRINUSE) return error.BindFailed;
        if (abstract) return error.AddressInUse;

        // If another server is live, refuse instead of hijacking its path.
        // A connection-refused result means the path is a stale socket.
        if (connect(name)) |connected| {
            var probe = connected;
            probe.close();
            return error.AddressInUse;
        } else |_| {}
        if (!pathIsSocket(@ptrCast(&server.path))) return error.PathNotSocket;
        _ = std.c.unlink(@ptrCast(&server.path));
        if (std.c.bind(fd, @ptrCast(&address.storage), address.len) != 0) {
            return error.BindFailed;
        }
        return finalizeServer(fd, &server);
    }

    fn finalizeServer(fd: posix.fd_t, server: *Server) !Server {
        if (std.c.listen(fd, 128) != 0) {
            if (!server.abstract) _ = std.c.unlink(@ptrCast(&server.path));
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
        if (!self.abstract) _ = std.c.unlink(@ptrCast(&self.path));
    }

    fn acceptFd(self: *Server) !posix.fd_t {
        const fd = if (builtin.os.tag == .linux) blk: {
            while (true) {
                const client = std.c.accept4(self.fd, null, null, posix.SOCK.CLOEXEC);
                if (client < 0 and posix.errno(client) == .INTR) continue;
                break :blk client;
            }
        } else blk: {
            while (true) {
                const client = std.c.accept(self.fd, null, null);
                if (client < 0 and posix.errno(client) == .INTR) continue;
                if (client >= 0) _ = std.c.fcntl(client, @as(c_int, std.c.F.SETFD), @as(c_int, std.c.FD_CLOEXEC));
                break :blk client;
            }
        };
        if (fd < 0) return error.AcceptFailed;
        return fd;
    }

    pub fn accept(self: *Server) !Connection {
        const fd = try self.acceptFd();
        configureSocket(fd);
        return .{ .fd = fd };
    }

    /// Accept a connection for a poll-driven server. On Linux no socket
    /// timeouts are installed: receives use `MSG_DONTWAIT` and sends use
    /// `MSG_DONTWAIT`, so the accept path saves the `setsockopt` syscalls.
    pub fn acceptNonBlocking(self: *Server) !Connection {
        const fd = try self.acceptFd();
        if (builtin.os.tag != .linux) configureSocket(fd);
        return .{ .fd = fd, .nonblocking = true };
    }
};

pub fn connect(path: []const u8) !Connection {
    const address = try Address.filesystem(path);
    return connectAddress(address);
}

pub fn connectAbstract(name: []const u8) !Connection {
    const address = try Address.abstractName(name);
    return connectAddress(address);
}

fn connectAddress(address: Address) !Connection {
    const fd = try unixStreamSocket();
    errdefer _ = std.c.close(fd);
    if (std.c.connect(fd, @ptrCast(&address.storage), address.len) != 0) {
        return error.ConnectFailed;
    }
    return .{ .fd = fd };
}

pub fn socketPair() ![2]Connection {
    var fds: [2]posix.fd_t = undefined;
    const socket_type: u32 = if (builtin.os.tag == .linux)
        posix.SOCK.STREAM | posix.SOCK.CLOEXEC
    else
        posix.SOCK.STREAM;
    if (std.c.socketpair(posix.AF.UNIX, socket_type, 0, &fds) != 0) {
        return error.SocketPairFailed;
    }
    if (builtin.os.tag != .linux) {
        setCloexec(fds[0]);
        setCloexec(fds[1]);
    }
    configureSocket(fds[0]);
    configureSocket(fds[1]);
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
    too_many.fd_count = max_fds + 1;
    try std.testing.expectError(error.TooManyDescriptors, too_many.validate());

    var unexpected_fd = good;
    unexpected_fd.fd_count = 2;
    try std.testing.expectError(error.UnexpectedDescriptor, unexpected_fd.validate());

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

    // Any descriptor exercises SCM_RIGHTS; a pipe keeps the test portable to
    // platforms without memfd.
    var pipe_fds: [2]posix.fd_t = undefined;
    if (std.c.pipe(&pipe_fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(pipe_fds[0]);
    defer _ = std.c.close(pipe_fds[1]);

    const layout = try abi.Layout.compute(1024, 8, 4, 1, 0, 0, 8, std.heap.page_size_min);
    const message = try ControlMessage.initOffer("seg", 7, layout, 1024, 8, 4, 11);
    try pair[0].sendOffer(message, pipe_fds[0]);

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

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "/tmp/commz-fd-offer-{d}", .{std.c.getpid()});
    const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = std.c.open(path.ptr, flags, @as(c_uint, 0o600));
    if (fd < 0) return error.CreateFailed;
    defer _ = std.c.close(fd);
    defer _ = std.c.unlink(path.ptr);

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

test "control: receive reassembles a split record" {
    var pair = try socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }

    var message = ControlMessage.initControl(.heartbeat);
    @memcpy(message.name[0..5], "split");
    const bytes = std.mem.asBytes(&message);
    const split = 7;
    if (std.c.write(pair[0].fd, bytes[0..split].ptr, split) != @as(isize, @intCast(split))) {
        return error.WriteFailed;
    }
    const rest = bytes.len - split;
    if (std.c.write(pair[0].fd, bytes[split..].ptr, rest) != @as(isize, @intCast(rest))) {
        return error.WriteFailed;
    }

    const result = try pair[1].receive();
    try std.testing.expectEqualStrings("split", result.message.nameSlice());
    try std.testing.expectEqual(@as(?posix.fd_t, null), result.fd);
}

test "control: peer credentials identify the socket peer" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var pair = try socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }

    const cred = try pair[0].peerCred();
    try std.testing.expectEqual(@as(i32, @intCast(std.c.getpid())), cred.pid);
    try std.testing.expectEqual(@as(u32, @intCast(std.c.getuid())), cred.uid);
}

test "control: fd offer validation bounds descriptor count" {
    var message = try ControlMessage.initFdOffer("fd/test", FdKind.generic);
    try message.validate();
    message.fd_count = 0;
    try std.testing.expectError(error.MissingDescriptor, message.validate());
    message.fd_count = 2;
    try message.validate();
    message.fd_count = max_fds + 1;
    try std.testing.expectError(error.TooManyDescriptors, message.validate());
    try std.testing.expectError(error.InvalidFdCount, ControlMessage.initFdOffers("fd/test", FdKind.generic, 0));
    try std.testing.expectError(error.InvalidFdCount, ControlMessage.initFdOffers("fd/test", FdKind.generic, max_fds + 1));

    var plain = ControlMessage.initControl(.heartbeat);
    plain.fd_count = 1;
    try std.testing.expectError(error.UnexpectedDescriptor, plain.validate());
}

const TempFile = struct {
    fd: posix.fd_t,
    path: [:0]u8,
};

fn createTempFile(name: []const u8, payload: []const u8) !TempFile {
    const allocator = std.testing.allocator;
    const raw_path = try std.fmt.allocPrint(allocator, "/tmp/{s}-{d}-{x}", .{ name, std.c.getpid(), platform.randomU32() });
    defer allocator.free(raw_path);
    const path = try allocator.dupeZ(u8, raw_path);
    const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = std.c.open(path.ptr, flags, @as(c_uint, 0o600));
    if (fd < 0) {
        allocator.free(path);
        return error.CreateFailed;
    }
    if (std.c.pwrite(fd, payload.ptr, payload.len, 0) != @as(isize, @intCast(payload.len))) {
        _ = std.c.close(fd);
        _ = std.c.unlink(path.ptr);
        allocator.free(path);
        return error.WriteFailed;
    }
    return .{ .fd = fd, .path = path };
}

test "control: multi-descriptor fd offer round trip" {
    var pair = try socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }

    const payloads = [_][]const u8{ "one", "two", "three" };
    var files: [payloads.len]TempFile = undefined;
    var created: usize = 0;
    defer {
        for (files[0..created]) |file| {
            _ = std.c.close(file.fd);
            _ = std.c.unlink(file.path.ptr);
            std.testing.allocator.free(file.path);
        }
    }
    var fds: [payloads.len]posix.fd_t = undefined;
    for (payloads, 0..) |payload, index| {
        files[created] = try createTempFile("commz-multi-fd", payload);
        fds[index] = files[created].fd;
        created += 1;
    }

    try pair[0].sendFdOffers("multi/fds", FdKind.generic, &fds);
    var set = try pair[1].receiveFdOffers();
    defer set.close();
    try std.testing.expectEqualStrings("multi/fds", set.name());
    try std.testing.expectEqual(FdKind.generic, set.fdKind());
    try std.testing.expectEqual(@as(usize, 3), set.fd_count);
    for (payloads, 0..) |payload, index| {
        var buffer: [16]u8 = undefined;
        const read_count = std.c.pread(set.fds[index], &buffer, payload.len, 0);
        try std.testing.expectEqual(@as(isize, @intCast(payload.len)), read_count);
        try std.testing.expectEqualStrings(payload, buffer[0..payload.len]);
    }

    // The single-fd wrapper must reject multi-fd records and close them.
    try pair[0].sendFdOffers("multi/fds", FdKind.generic, fds[0..2]);
    try std.testing.expectError(error.TooManyDescriptors, pair[1].receive());
}

test "control: sendBatch writes records in order" {
    var pair = try socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }
    var messages: [3]ControlMessage = undefined;
    for (&messages, 0..) |*message, index| {
        message.* = ControlMessage.initControl(.heartbeat);
        const name = std.fmt.bufPrint(message.name[0..], "batch-{d}", .{index}) catch unreachable;
        _ = name;
    }
    try pair[0].sendBatch(&messages);
    for (0..messages.len) |index| {
        const result = try pair[1].receive();
        if (result.fd) |fd| _ = std.c.close(fd);
        var expected: [16]u8 = undefined;
        const expected_name = std.fmt.bufPrint(expected[0..], "batch-{d}", .{index}) catch unreachable;
        try std.testing.expectEqualStrings(expected_name, result.message.nameSlice());
    }
}

test "control: nonblocking reader preserves a partial record" {
    var pair = try socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }
    var message = ControlMessage.initControl(.heartbeat);
    @memcpy(message.name[0..5], "chunk");
    const bytes = std.mem.asBytes(&message);
    const split = 11;
    if (std.c.write(pair[0].fd, bytes[0..split].ptr, split) != @as(isize, @intCast(split))) {
        return error.WriteFailed;
    }
    var reader = Reader{};
    defer reader.reset();
    try std.testing.expect((try reader.tryRead(&pair[1])) == null);
    const rest = bytes.len - split;
    if (std.c.write(pair[0].fd, bytes[split..].ptr, rest) != @as(isize, @intCast(rest))) {
        return error.WriteFailed;
    }
    var record = (try reader.tryRead(&pair[1])) orelse return error.MissingRecord;
    defer record.close();
    try std.testing.expectEqualStrings("chunk", record.message.nameSlice());
}

test "control: abstract socket round trip" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "commz-abstract-{d}-{x}", .{ std.c.getpid(), platform.randomU32() });
    var server = try Server.initAbstract(name);
    defer server.deinit();
    var client = try connectAbstract(name);
    defer client.close();
    var accepted = try server.accept();
    defer accepted.close();

    var message = ControlMessage.initControl(.heartbeat);
    @memcpy(message.name[0..7], "abs-msg");
    try client.send(message, null);
    const result = try accepted.receive();
    try std.testing.expectEqualStrings("abs-msg", result.message.nameSlice());
}

test "control: stale path replacement refuses a regular file" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const file = try createTempFile("commz-not-socket", "keep");
    defer {
        _ = std.c.close(file.fd);
        _ = std.c.unlink(file.path.ptr);
        std.testing.allocator.free(file.path);
    }
    try std.testing.expectError(error.PathNotSocket, Server.init(file.path));
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 4), std.c.pread(file.fd, &buffer, buffer.len, 0));
    try std.testing.expectEqualStrings("keep", &buffer);
}
