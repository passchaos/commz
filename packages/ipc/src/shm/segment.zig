//! Shared-memory segment lifecycle: memfd creation, `mmap(MAP_SHARED)` attach,
//! explicit header validation, and stale-owner reclamation.
//!
//! Linux is the primary target. `memfd_create` + `SCM_RIGHTS` is used instead of
//! `shm_open` so that a segment can be transferred without a filesystem name.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const operation = @import("operation.zig");
const mapping = @import("mapping.zig");
const epoch = @import("generation.zig");

pub const Config = struct {
    /// Maximum complete mapping, including headers, rings and page padding.
    /// Creation is rejected before allocating a descriptor or mapping pages.
    max_mapping_bytes: u64 = std.math.maxInt(u64),
    name: []const u8 = "commz",
    segment_id: u32 = 0,
    block_size: u64 = 4096,
    block_count: u64 = 256,
    ring_capacity: u64 = 64,
    owner_pid: u32 = 0,
    /// Single-producer/single-consumer ring fast path.
    spsc: bool = false,
    /// Single-block direct handoff: bypass the ring and use the block state as
    /// the queue. Requires `spsc`, `block_count == 1` and no inline payloads.
    direct: bool = false,
    /// Compact SPSC free-list array: the producer pops from `free_head`, the
    /// consumer pushes at `free_tail`, and publish does not write the block
    /// header. Requires `spsc` and volatile durability.
    flat_free: bool = false,
    /// Cached-index SPSC ring: skip per-slot sequence words.
    cached_ring: bool = false,
    /// Compact block-only cached ring: two handles per slot, no per-slot
    /// metadata. Requires `cached_ring` and `spsc`.
    compact_ring: bool = false,
    /// Update free/published statistics counters. Disable for latency-critical
    /// topics that do not need `Topic.stats()`.
    track_stats: bool = true,
    /// Maximum payload stored inline in a ring slot (0 disables inline).
    inline_max_bytes: u16 = 0,
    /// Application user-header bytes between the block header and payload.
    user_header_bytes: u16 = 0,
    /// Payload start alignment inside a block.
    payload_alignment: u16 = 8,
    /// Fan-out subscriber slots. One keeps the legacy single-ring layout; more
    /// than one allocates a subscriber table and one ring per subscriber.
    max_subscribers: u32 = 1,
    recover_borrowers: bool = false,
    recover_direct: bool = false,
    /// Per-subscriber overflow policy stored in the segment header so attached
    /// fan-out subscribers inherit the creator's policy.
    subscriber_overflow: u32 = 1,
    /// Late-joiner history depth (0 disables history). Must be a power of two
    /// and no larger than `ring_capacity`.
    history_depth: u32 = 0,
    /// Prefault the mapping at creation (`MAP_POPULATE`).
    prefault: bool = false,
    /// Best-effort `mlock` of the segment mapping.
    lock_memory: bool = false,
};

pub const Error = error{
    UnsupportedPlatform,
    InvalidName,
    InvalidConfiguration,
    TruncateFailed,
    CreateFailed,
    DoesNotExist,
    InvalidHeader,
    VersionMismatch,
    SegmentTooLarge,
    SegmentNotStale,
    BorrowersAlive,
    OutOfMemory,
} || operation.Error || epoch.Error || posix.MMapError || posix.MemFdCreateError;

pub const Segment = struct {
    fd: posix.fd_t,
    memory: []align(std.heap.page_size_min) u8,
    header: *abi.SegmentHeader,
    owns_fd: bool,
    owns_mapping: bool,
    locked: bool = false,
    process_identity: u64 = 0,
    process_index: std.atomic.Value(u32) = .init(std.math.maxInt(u32)),

    const page_size = std.heap.page_size_min;
    /// macOS `shm_open` uses `PSHMNAMLEN` (31 bytes including the leading
    /// slash); Linux accepts much longer names. Use one buffer size and reject
    /// platform-invalid names before calling into libc.
    const max_shm_name_bytes = 108;
    fn maxShmName() usize {
        return if (builtin.os.tag == .macos) 31 else max_shm_name_bytes;
    }

    fn setCloexec(fd: posix.fd_t) void {
        _ = std.c.fcntl(fd, @as(c_int, std.c.F.SETFD), @as(c_int, std.c.FD_CLOEXEC));
    }

    pub fn create(config: Config) Error!Segment {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
        if (config.name.len == 0 or config.name.len > abi.max_name_len) return error.InvalidName;

        const layout = try computeLayout(config);

        const fd = try createSharedFd(config.name, layout.total_size);
        errdefer _ = std.c.close(fd);

        const memory = try posix.mmap(
            null,
            @intCast(layout.total_size),
            .{ .READ = true, .WRITE = true },
            if (builtin.os.tag == .linux)
                .{ .TYPE = .SHARED, .POPULATE = config.prefault }
            else
                .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer posix.munmap(memory);
        if (builtin.os.tag == .linux) {
            posix.madvise(memory.ptr, memory.len, std.posix.MADV.HUGEPAGE) catch {};
        }
        const locked = config.lock_memory and
            std.c.mlock(@ptrCast(memory.ptr), memory.len) == 0;

        var segment = Segment{
            .fd = fd,
            .process_identity = platform.processIdentity(),
            .memory = memory,
            .header = @ptrCast(@alignCast(memory.ptr)),
            .owns_fd = true,
            .owns_mapping = true,
            .locked = locked,
        };
        try segment.initialize(config, layout);
        return segment;
    }

    /// Create a named POSIX shared-memory segment. The name is kept in the
    /// filesystem namespace (for example `/dev/shm` on Linux); the registry is
    /// responsible for unlinking it when the owner exits.
    pub fn createNamed(segment_name: []const u8, shm_name: []const u8, config: Config) Error!Segment {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
        if (segment_name.len == 0 or segment_name.len > abi.max_name_len) return error.InvalidName;
        const layout = try computeLayout(config);
        const fd = try createNamedFd(shm_name, layout.total_size);
        errdefer _ = std.c.close(fd);

        const memory = try posix.mmap(
            null,
            @intCast(layout.total_size),
            .{ .READ = true, .WRITE = true },
            if (builtin.os.tag == .linux)
                .{ .TYPE = .SHARED, .POPULATE = config.prefault }
            else
                .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer posix.munmap(memory);
        if (builtin.os.tag == .linux) {
            posix.madvise(memory.ptr, memory.len, std.posix.MADV.HUGEPAGE) catch {};
        }
        const locked = config.lock_memory and
            std.c.mlock(@ptrCast(memory.ptr), memory.len) == 0;

        var segment = Segment{
            .fd = fd,
            .process_identity = platform.processIdentity(),
            .memory = memory,
            .header = @ptrCast(@alignCast(memory.ptr)),
            .owns_fd = true,
            .owns_mapping = true,
            .locked = locked,
        };
        try segment.initialize(config, layout);
        return segment;
    }

    /// Attach to a named POSIX shared-memory segment.
    pub fn attachNamed(shm_name: []const u8) Error!Segment {
        return attachNamedBounded(shm_name, std.math.maxInt(u64));
    }

    pub fn attachNamedBounded(shm_name: []const u8, max_mapping_bytes: u64) Error!Segment {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
        if (shm_name.len == 0 or shm_name.len >= maxShmName() or shm_name[0] != '/') return error.InvalidName;
        var name_buf: [max_shm_name_bytes]u8 = [_]u8{0} ** max_shm_name_bytes;
        @memcpy(name_buf[0..shm_name.len], shm_name);
        const flags: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .ACCMODE = .RDWR })));
        const fd = std.c.shm_open(@ptrCast(&name_buf), flags, @as(c_uint, 0));
        if (fd < 0) return error.DoesNotExist;
        setCloexec(fd);
        return attachBounded(fd, max_mapping_bytes) catch |err| {
            _ = std.c.close(fd);
            return err;
        };
    }

    /// Attach to a segment received over a control plane. The caller owns `fd`
    /// after this call on success; on failure the fd is left untouched.
    pub fn attach(fd: posix.fd_t) Error!Segment {
        return attachBounded(fd, std.math.maxInt(u64));
    }

    /// Read only the header before admitting the complete mapping. Failure
    /// retains the caller's descriptor, as with `attach`.
    pub fn attachBounded(fd: posix.fd_t, max_mapping_bytes: u64) Error!Segment {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;

        if (max_mapping_bytes < std.heap.pageSize()) return error.SegmentTooLarge;
        // A stack snapshot avoids simultaneously mapping a header probe and
        // the complete segment. Short/truncated descriptors fail as input.
        var probe: abi.SegmentHeader = undefined;
        const bytes = std.mem.asBytes(&probe);
        var offset: usize = 0;
        while (offset < bytes.len) {
            const read = std.c.pread(fd, bytes.ptr + offset, bytes.len - offset, @intCast(offset));
            if (read <= 0) {
                if (read < 0 and posix.errno(read) == .INTR) continue;
                return error.InvalidHeader;
            }
            offset += @intCast(read);
        }
        if (probe.magic != abi.magic) return error.InvalidHeader;
        if (probe.abi_version != abi.abi_version or probe.abi_version_minor != abi.abi_version_minor) {
            return error.VersionMismatch;
        }
        if (!probe.isValid()) return error.InvalidHeader;
        if (!layoutMatches(&probe)) return error.InvalidHeader;

        const total_size = probe.total_size;
        if (try mapping.systemSize(total_size) > max_mapping_bytes) return error.SegmentTooLarge;
        // Verify the declared last byte without changing the shared file
        // offset. This also rejects a valid header over a truncated body.
        var last_byte: u8 = 0;
        while (true) {
            const read = std.c.pread(fd, @ptrCast(&last_byte), 1, @intCast(total_size - 1));
            if (read < 0 and posix.errno(read) == .INTR) continue;
            if (read != 1) return error.InvalidHeader;
            break;
        }
        const memory = try posix.mmap(
            null,
            @intCast(total_size),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer posix.munmap(memory);
        if (builtin.os.tag == .linux) {
            posix.madvise(memory.ptr, memory.len, std.posix.MADV.HUGEPAGE) catch {};
        }

        const header: *abi.SegmentHeader = @ptrCast(@alignCast(memory.ptr));
        if (!header.isValid()) return error.InvalidHeader;
        if (!layoutMatches(header)) return error.InvalidHeader;
        if (header.total_size != total_size) return error.InvalidHeader;

        return .{
            .fd = fd,
            .process_identity = platform.processIdentity(),
            .memory = memory,
            .header = header,
            .owns_fd = true,
            .owns_mapping = true,
        };
    }

    /// Attach without taking ownership of the descriptor.
    pub fn attachBorrowed(fd: posix.fd_t) Error!Segment {
        var segment = try attach(fd);
        segment.owns_fd = false;
        return segment;
    }

    pub fn deinit(self: *Segment) void {
        if (self.owns_mapping) {
            if (self.locked) {
                _ = std.c.munlock(@ptrCast(self.memory.ptr), self.memory.len);
                self.locked = false;
            }
            posix.munmap(self.memory);
            self.owns_mapping = false;
        }
        if (self.owns_fd) {
            _ = std.c.close(self.fd);
            self.owns_fd = false;
        }
    }

    pub fn markStale(self: *Segment) void {
        const old = @atomicLoad(u32, &self.header.flags, .acquire);
        @atomicStore(u32, &self.header.flags, old | abi.Flags.stale, .release);
    }

    pub fn isStale(self: *const Segment) bool {
        const flags = @atomicLoad(u32, &self.header.flags, .acquire);
        if (flags & abi.Flags.stale != 0) return true;
        return !self.ownerAlive();
    }

    pub fn ownerAlive(self: *const Segment) bool {
        return platform.processAlive(self.header.owner_pid);
    }

    /// Reset the allocator and ring after the owner has died. The segment
    /// generation is bumped so every handle issued before the crash is stale.
    /// Returns `error.SegmentNotStale` when the owner is still alive unless
    /// `force` is set.
    pub fn reclaim(self: *Segment, force: bool) Error!void {
        var direct_guard: ?@import("direct_runtime.zig").Gate = null;
        if (self.header.flags & abi.Flags.recover_direct != 0) {
            direct_guard = @import("direct_runtime.zig").reclaimGuard(self) catch |err| switch (err) {
                error.BorrowersAlive => return error.BorrowersAlive,
                else => return error.InvalidHeader,
            };
        }
        defer if (direct_guard) |guard| guard.release();
        var maintenance_guard = try operation.maintenance(self);
        defer maintenance_guard.deinit();
        if (!force and !self.isStale()) return error.SegmentNotStale;

        const header = self.header;
        // A forced owner takeover still cannot reset data owned by a live
        // subscriber. The caller must create a replacement generation.
        if (header.flags & (abi.Flags.fanout | abi.Flags.recover_direct) != 0) {
            for (self.subscriberSlots()[0..header.max_subscribers]) |*slot| {
                const raw_state = slot.state.load(.acquire);
                if (raw_state == abi.subscriber_free) continue;
                const embedded = if (header.flags & abi.Flags.recover_borrowers != 0 and
                    abi.subscriberState(raw_state) == abi.subscriber_claiming) raw_state >> 3 else 0;
                const owner = if (embedded != 0) embedded else slot.pid;
                if (owner == 0 or platform.processAlive(owner)) return error.BorrowersAlive;
            }
        }
        if (header.flags & abi.Flags.recover_borrowers != 0 and header.flags & abi.Flags.recover_direct == 0) {
            for (0..@intCast(header.block_count)) |index| {
                const block = self.blockAt(header.data_offset + @as(u64, index) * header.block_size);
                const refs: *const @import("ownership.zig").References = @ptrCast(@alignCast(&block.refcount));
                if (refs.count() != 0) return error.BorrowersAlive;
            }
        }
        epoch.validateReset(self) catch {
            epoch.exhaust(header);
            return error.GenerationExhausted;
        };
        if (direct_guard != null) {
            // Invalidate cached producer stamps before resetting the block.
            // A claimant racing the gate cannot alias a post-reset owner.
            for (self.processSlots()) |*row| {
                const next = row.generation.load(.monotonic) + 1;
                row.generation.store(next, .release);
                row.identity.store(0, .release);
                row.active.store(0, .release);
            }
        }
        header.generation += 1;
        header.owner_pid = platform.pid();
        // Preserve the `shared` bit: reclaim is normally performed by an
        // attacher after the owner died, so peers still exist and must keep
        // using the futex wake path. Dropping the bit would send publishers
        // back to the process-local eventfd and lose cross-process wakeups.
        const keep_flags = header.flags & (abi.Flags.shared | abi.Flags.spsc | abi.Flags.no_stats | abi.Flags.direct | abi.Flags.flat_free | abi.Flags.cached_ring | abi.Flags.compact_ring | abi.Flags.fanout | abi.Flags.recover_borrowers | abi.Flags.recover_direct);
        header.flags = abi.Flags.owner_alive | keep_flags;

        header.ring_head.store(0, .release);
        header.ring_tail.store(0, .release);
        header.wake_seq.store(0, .release);
        header.waiters.store(0, .release);
        // A crashed owner may have died while holding the transient-local
        // latch lock. Without this reset, the next publisher would spin
        // forever in `Topic.latch`.
        header.latch_lock.store(0, .release);
        header.published_count.store(0, .release);
        header.dropped_count.store(0, .release);
        header.free_count.store(header.block_count, .release);
        header.latched_offset.store(0, .release);
        header.latched_generation.store(0, .release);
        header.latched_length.store(0, .release);
        header.last_publish_ns.store(0, .release);
        header.liveliness_ns.store(platform.epochNanos(), .release);
        _ = header.membership_epoch.fetchAdd(1, .acq_rel);
        header.subscriber_count.store(0, .release);
        header.history_head.store(0, .release);
        header.history_count.store(0, .release);

        // Rebuild the free list and invalidate every outstanding handle.
        var index: u64 = 0;
        const gens = self.generations();
        if (header.flags & abi.Flags.flat_free != 0) {
            if (header.flags & abi.Flags.spsc != 0) {
                const entries = self.freeEntries();
                while (index < header.block_count) : (index += 1) {
                    const offset = header.data_offset + index * header.block_size;
                    const block = self.blockAt(offset);
                    const block_generation = gens[index] + 1;
                    const generation_bits = @as(u64, block_generation) << 32;
                    block.* = abi.BlockHeader.init();
                    block.generation.store(block_generation, .release);
                    block.state.store(@intFromEnum(abi.BlockState.free), .release);
                    block.next_free.store(index, .monotonic);
                    entries[index] = generation_bits | index;
                    gens[index] = @truncate(block_generation);
                }
            } else {
                const slots = self.freeSlots();
                const capacity = abi.Layout.freeListCapacity(header.block_count);
                var slot_index: u64 = 0;
                while (slot_index < capacity) : (slot_index += 1) {
                    const ready = slot_index < header.block_count;
                    const generation_bits = if (ready) @as(u64, @intCast(self.blockAt(header.data_offset + slot_index * header.block_size).generation.load(.monotonic) + 1)) << 32 else 0;
                    slots[slot_index] = .{
                        .seq = std.atomic.Value(u64).init(if (ready) slot_index + 1 else slot_index),
                        .entry = if (ready) generation_bits | slot_index else 0,
                    };
                }
                while (index < header.block_count) : (index += 1) {
                    const offset = header.data_offset + index * header.block_size;
                    const block = self.blockAt(offset);
                    const block_generation = block.generation.load(.monotonic) + 1;
                    block.* = abi.BlockHeader.init();
                    block.generation.store(block_generation, .release);
                    block.state.store(@intFromEnum(abi.BlockState.free), .release);
                    block.next_free.store(index, .monotonic);
                    gens[index] = @truncate(block_generation);
                }
            }
            header.free_head.store(0, .release);
            header.free_tail.store(header.block_count, .release);
            header.free_lock.store(0, .release);
        } else {
            self.zeroGenerations(header.block_count);
            var first_offset: u64 = 0;
            while (index < header.block_count) : (index += 1) {
                const offset = header.data_offset + index * header.block_size;
                const block = self.blockAt(offset);
                // Direct allocation advances its own block epoch. Rebasing
                // it on the unrelated random segment epoch can reuse an old
                // cancelled loan's generation after a forced reset.
                const block_generation = block.generation.load(.monotonic) + 1;
                block.* = abi.BlockHeader.init();
                block.generation.store(block_generation, .release);
                block.state.store(@intFromEnum(abi.BlockState.free), .release);
                block.refcount.store(0, .release);
                block.payload_len.store(0, .release);
                if (index + 1 < header.block_count) {
                    block.next_free.store(offset + header.block_size, .monotonic);
                } else {
                    block.next_free.store(0, .monotonic);
                }
                if (index == 0) first_offset = offset;
            }
            header.free_head.store(first_offset, .release);
        }

        if (header.max_subscribers > 1) {
            const subscriber_slots = self.subscriberSlots();
            var subscriber_index: u32 = 0;
            while (subscriber_index < header.max_subscribers) : (subscriber_index += 1) {
                const slot = &subscriber_slots[subscriber_index];
                const generation = slot.generation.load(.monotonic) + 1;
                slot.* = abi.SubscriberSlot.initEmpty();
                slot.generation.store(generation, .release);
                const ring_slots = self.ringSlotsAt(subscriber_index);
                var i: u64 = 0;
                while (i < header.ring_capacity) : (i += 1) {
                    ring_slots[i] = abi.RingSlot.initEmpty();
                    ring_slots[i].seq.store(i, .release);
                }
            }
        } else {
            const slots = self.ringSlots();
            var i: u64 = 0;
            while (i < header.ring_capacity) : (i += 1) {
                slots[i] = abi.RingSlot.initEmpty();
                slots[i].seq.store(i, .release);
            }
        }

        if (header.history_depth != 0) {
            const history_raw: [*]u8 = @ptrCast(self.historyEntries());
            @memset(history_raw[0 .. header.history_depth * @sizeOf(abi.MessageHandle)], 0);
        }
    }

    pub fn blockAt(self: *const Segment, offset: u64) *abi.BlockHeader {
        return @ptrCast(@alignCast(self.memory.ptr + offset));
    }

    pub fn ringSlots(self: *const Segment) [*]abi.RingSlot {
        return @ptrCast(@alignCast(self.memory.ptr + self.header.ring_offset));
    }

    /// Ring slots for one fan-out subscriber. The rings are contiguous, each
    /// `ring_capacity` slots long.
    pub fn ringSlotsAt(self: *const Segment, index: u32) [*]abi.RingSlot {
        const stride = self.header.ring_capacity * @sizeOf(abi.RingSlot);
        return @ptrCast(@alignCast(self.memory.ptr + self.header.ring_offset + index * stride));
    }

    pub fn processSlots(self: *const Segment) *[abi.max_processes]abi.ProcessSlot {
        const offset = self.header.subscriber_offset + @as(u64, self.header.max_subscribers) * @sizeOf(abi.SubscriberSlot);
        return @ptrCast(@alignCast(self.memory.ptr + offset));
    }

    /// Fan-out subscriber table. Only valid when `max_subscribers > 1`.
    pub fn subscriberSlots(self: *const Segment) [*]abi.SubscriberSlot {
        return @ptrCast(@alignCast(self.memory.ptr + self.header.subscriber_offset));
    }

    /// Late-joiner history ring. Only valid when `history_depth > 0`.
    pub fn historyEntries(self: *const Segment) [*]abi.MessageHandle {
        return @ptrCast(@alignCast(self.memory.ptr + self.header.history_offset));
    }

    /// Compact free-list slots. `entry` is
    /// `(generation: u32 << 32) | block_index: u32`; `seq` makes the slot a
    /// Vyukov ring cell for multi-producer/multi-consumer allocators.
    pub fn freeSlots(self: *const Segment) [*]abi.FreeSlot {
        return @ptrCast(@alignCast(self.memory.ptr + self.header.free_list_offset));
    }

    /// Packed 8-byte free entries used by the SPSC path. The region is large
    /// enough for the 16-byte MPMC slots, so SPSC packs entries contiguously.
    pub fn freeEntries(self: *const Segment) [*]u64 {
        return @ptrCast(@alignCast(self.memory.ptr + self.header.free_list_offset));
    }

    /// Contiguous per-block `u32` generation array used by flat SPSC topics.
    pub fn generations(self: *const Segment) [*]u32 {
        return @ptrCast(@alignCast(self.memory.ptr + self.header.generation_offset));
    }

    fn zeroGenerations(self: *const Segment, block_count: u64) void {
        const packed_bytes = block_count * @sizeOf(u32);
        const packed_base: [*]u8 = self.memory.ptr + self.header.generation_offset;
        @memset(packed_base[0..@intCast(packed_bytes)], 0);
    }

    pub fn name(self: *const Segment) []const u8 {
        const raw = &self.header.name;
        const len = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        return raw[0..len];
    }

    /// Actual VMA footprint; the ABI's declared/file size can be smaller on
    /// a host whose runtime pages exceed the target's minimum page size.
    pub fn mappedSize(self: *const Segment) u64 {
        return mapping.systemSize(self.memory.len) catch unreachable;
    }

    pub fn mappingSizeFor(length: u64) Error!u64 {
        return mapping.systemSize(length);
    }

    pub fn totalSize(self: *const Segment) u64 {
        return self.header.total_size;
    }

    pub fn segmentId(self: *const Segment) u32 {
        return self.header.segment_id;
    }

    fn computeLayout(config: Config) Error!abi.Layout {
        if (config.recover_borrowers and
            (config.max_subscribers <= 1 or config.direct or config.flat_free)) return error.InvalidConfiguration;
        if (config.recover_direct and (!config.direct or config.max_subscribers != 1)) return error.InvalidConfiguration;
        const layout = abi.Layout.computeWithActors(
            config.block_size,
            config.block_count,
            config.ring_capacity,
            config.max_subscribers,
            config.history_depth,
            config.user_header_bytes,
            config.payload_alignment,
            page_size,
            config.recover_direct,
        ) catch |err| switch (err) {
            error.LayoutOverflow => return error.SegmentTooLarge,
            else => return error.InvalidConfiguration,
        };
        if (try mapping.systemSize(layout.total_size) > config.max_mapping_bytes) return error.SegmentTooLarge;
        return layout;
    }

    /// Recompute the layout from the header fields and require every offset to
    /// match exactly. `isValid` proves the offsets are monotonic and aligned;
    /// this check also rejects inconsistent padding and a hostile oversized
    /// `total_size` before the full mapping is created.
    fn layoutMatches(header: *const abi.SegmentHeader) bool {
        const layout = abi.Layout.computeWithActors(
            header.block_size,
            header.block_count,
            header.ring_capacity,
            header.max_subscribers,
            header.history_depth,
            header.user_header_bytes,
            header.payload_alignment,
            page_size,
            header.flags & abi.Flags.recover_direct != 0,
        ) catch return false;
        return layout.ring_offset == header.ring_offset and
            layout.subscriber_offset == header.subscriber_offset and
            layout.history_offset == header.history_offset and
            layout.free_list_offset == header.free_list_offset and
            layout.generation_offset == header.generation_offset and
            layout.data_offset == header.data_offset and
            layout.total_size == header.total_size;
    }

    fn createNamedFd(shm_name: []const u8, size: u64) Error!posix.fd_t {
        if (shm_name.len == 0 or shm_name.len >= maxShmName() or shm_name[0] != '/') return error.InvalidName;
        var name_buf: [max_shm_name_bytes]u8 = [_]u8{0} ** max_shm_name_bytes;
        @memcpy(name_buf[0..shm_name.len], shm_name);
        // macOS rejects `O_CLOEXEC` in `shm_open` (EINVAL); set it with fcntl
        // after the descriptor exists on every platform.
        const flags: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true })));
        const fd = std.c.shm_open(@ptrCast(&name_buf), flags, @as(c_uint, 0o600));
        if (fd < 0) return error.CreateFailed;
        setCloexec(fd);
        if (std.c.ftruncate(fd, @intCast(size)) != 0) {
            _ = std.c.close(fd);
            return error.TruncateFailed;
        }
        return fd;
    }

    fn createSharedFd(segment_name: []const u8, size: u64) Error!posix.fd_t {
        if (builtin.os.tag == .linux) {
            const fd = try posix.memfd_create(segment_name, posix.MFD.CLOEXEC | posix.MFD.ALLOW_SEALING);
            if (std.c.ftruncate(fd, @intCast(size)) != 0) {
                _ = std.c.close(fd);
                return error.TruncateFailed;
            }
            return fd;
        }
        if (builtin.os.tag == .macos) {
            var shm_name_buf: [96]u8 = undefined;
            const shm_name = std.fmt.bufPrintZ(&shm_name_buf, "/commz-{d}-{x}", .{
                platform.pid(),
                platform.randomU32(),
            }) catch return error.InvalidName;
            const open_flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true };
            const fd = std.c.shm_open(
                shm_name.ptr,
                @intCast(@as(u32, @bitCast(open_flags))),
                @as(c_uint, 0o600),
            );
            if (fd < 0) return error.CreateFailed;
            setCloexec(fd);
            // Unlink immediately: the descriptor stays valid and can be passed
            // with SCM_RIGHTS; the object disappears when the last fd closes.
            _ = std.c.shm_unlink(shm_name.ptr);
            if (std.c.ftruncate(fd, @intCast(size)) != 0) {
                _ = std.c.close(fd);
                return error.TruncateFailed;
            }
            return fd;
        }
        return error.UnsupportedPlatform;
    }

    fn initialize(self: *Segment, config: Config, layout: abi.Layout) Error!void {
        const header = self.header;
        header.* = abi.SegmentHeader.initEmpty();
        header.magic = abi.magic;
        header.abi_version = abi.abi_version;
        header.abi_version_minor = abi.abi_version_minor;
        header.header_size = abi.segment_header_bytes;
        header.segment_id = if (config.segment_id != 0) config.segment_id else randomId();
        header.flags = abi.Flags.owner_alive |
            (if (config.spsc) abi.Flags.spsc else 0) |
            (if (config.direct) abi.Flags.direct else 0) |
            (if (config.flat_free) abi.Flags.flat_free else 0) |
            (if (config.cached_ring) abi.Flags.cached_ring else 0) |
            (if (config.compact_ring) abi.Flags.compact_ring else 0) |
            (if (config.max_subscribers > 1) abi.Flags.fanout else 0) |
            (if (config.recover_borrowers) abi.Flags.recover_borrowers else 0) |
            (if (config.recover_direct) abi.Flags.recover_direct else 0) |
            (if (!config.track_stats) abi.Flags.no_stats else 0);
        header.owner_pid = if (config.owner_pid != 0) config.owner_pid else platform.pid();
        header.generation = randomId64();
        header.total_size = layout.total_size;
        header.block_size = config.block_size;
        header.block_count = config.block_count;
        header.data_offset = layout.data_offset;
        header.ring_offset = layout.ring_offset;
        header.ring_capacity = config.ring_capacity;
        header.free_list_offset = layout.free_list_offset;
        header.generation_offset = layout.generation_offset;
        header.inline_max_bytes = config.inline_max_bytes;
        header.user_header_bytes = config.user_header_bytes;
        header.payload_alignment = config.payload_alignment;
        header.max_subscribers = config.max_subscribers;
        header.subscriber_overflow = config.subscriber_overflow;
        header.membership_epoch.store(0, .release);
        header.subscriber_offset = layout.subscriber_offset;
        header.subscriber_count.store(0, .release);
        header.history_depth = config.history_depth;
        header.history_offset = layout.history_offset;
        header.history_head.store(0, .release);
        header.history_count.store(0, .release);

        @memset(&header.name, 0);
        @memcpy(header.name[0..config.name.len], config.name);

        header.free_head.store(0, .release);
        header.free_count.store(config.block_count, .release);
        header.liveliness_ns.store(platform.epochNanos(), .release);

        var index: u64 = 0;
        self.zeroGenerations(config.block_count);
        if (config.flat_free) {
            if (config.spsc) {
                const entries = self.freeEntries();
                while (index < config.block_count) : (index += 1) {
                    const offset = layout.data_offset + index * layout.block_stride;
                    const block = self.blockAt(offset);
                    block.* = abi.BlockHeader.init();
                    block.next_free.store(index, .monotonic);
                    entries[index] = index;
                }
            } else {
                const slots = self.freeSlots();
                const capacity = abi.Layout.freeListCapacity(config.block_count);
                var slot_index: u64 = 0;
                while (slot_index < capacity) : (slot_index += 1) {
                    const ready = slot_index < config.block_count;
                    slots[slot_index] = .{
                        .seq = std.atomic.Value(u64).init(if (ready) slot_index + 1 else slot_index),
                        .entry = if (ready) slot_index else 0,
                    };
                }
                while (index < config.block_count) : (index += 1) {
                    const offset = layout.data_offset + index * layout.block_stride;
                    const block = self.blockAt(offset);
                    block.* = abi.BlockHeader.init();
                    block.next_free.store(index, .monotonic);
                }
            }
            header.free_head.store(0, .release);
            header.free_tail.store(config.block_count, .release);
        } else {
            var first_offset: u64 = 0;
            while (index < config.block_count) : (index += 1) {
                const offset = layout.data_offset + index * layout.block_stride;
                const block = self.blockAt(offset);
                block.* = abi.BlockHeader.init();
                if (index + 1 < config.block_count) {
                    block.next_free.store(offset + layout.block_stride, .monotonic);
                } else {
                    block.next_free.store(0, .monotonic);
                }
                if (index == 0) first_offset = offset;
            }
            header.free_head.store(first_offset, .release);
        }

        if (config.max_subscribers > 1) {
            const subscriber_slots = self.subscriberSlots();
            var subscriber_index: u32 = 0;
            while (subscriber_index < config.max_subscribers) : (subscriber_index += 1) {
                subscriber_slots[subscriber_index] = abi.SubscriberSlot.initEmpty();
                const ring_slots = self.ringSlotsAt(subscriber_index);
                var i: u64 = 0;
                while (i < config.ring_capacity) : (i += 1) {
                    ring_slots[i] = abi.RingSlot.initEmpty();
                    ring_slots[i].seq.store(i, .monotonic);
                }
            }
        } else {
            const slots = self.ringSlots();
            var i: u64 = 0;
            while (i < config.ring_capacity) : (i += 1) {
                slots[i] = abi.RingSlot.initEmpty();
                slots[i].seq.store(i, .monotonic);
            }
        }

        if (config.max_subscribers > 1 or config.recover_direct) {
            if (config.recover_direct) self.subscriberSlots()[0] = abi.SubscriberSlot.initEmpty();
            for (self.processSlots()) |*slot| slot.* = .{};
        }

        if (config.history_depth != 0) {
            const history_raw: [*]u8 = @ptrCast(self.historyEntries());
            @memset(history_raw[0 .. config.history_depth * @sizeOf(abi.MessageHandle)], 0);
        }

        if (!header.isValid()) return error.InvalidHeader;
        if (!layoutMatches(header)) return error.InvalidHeader;
    }

    fn randomId() u32 {
        const value = platform.randomU32();
        return if (value == 0) 1 else value;
    }

    fn randomId64() u64 {
        const value = platform.randomU64();
        return if (value == 0) 1 else value;
    }
};

test "segment: create/attach round trip preserves layout" {
    var created = try Segment.create(.{ .name = "commz-test", .block_size = 1024, .block_count = 32, .ring_capacity = 8 });
    defer created.deinit();

    var attached = try Segment.attachBorrowed(created.fd);
    defer attached.deinit();

    try std.testing.expectEqual(created.header.segment_id, attached.header.segment_id);
    try std.testing.expectEqual(created.header.total_size, attached.header.total_size);
    try std.testing.expectEqualStrings("commz-test", attached.name());
    try std.testing.expect(attached.header.isValid());
}

test "segment: hostile header is rejected" {
    var created = try Segment.create(.{ .name = "commz-hostile", .block_size = 1024, .block_count = 16, .ring_capacity = 8 });
    defer created.deinit();

    const saved = created.header.magic;
    created.header.magic = 0;
    defer created.header.magic = saved;

    try std.testing.expectError(error.InvalidHeader, Segment.attachBorrowed(created.fd));
}

test "segment: inconsistent layout offsets are rejected" {
    var created = try Segment.create(.{ .name = "commz-layout-mismatch", .block_size = 1024, .block_count = 16, .ring_capacity = 8 });
    defer created.deinit();

    const saved = created.header.data_offset;
    created.header.data_offset += 64;
    defer created.header.data_offset = saved;

    try std.testing.expectError(error.InvalidHeader, Segment.attachBorrowed(created.fd));
}

test "segment: reclaim invalidates stale handles and resets queue" {
    var created = try Segment.create(.{ .name = "commz-reclaim", .block_size = 1024, .block_count = 16, .ring_capacity = 8 });
    defer created.deinit();

    const stale_generation = created.header.generation;
    created.header.owner_pid = 999_999_999; // no such process
    try created.reclaim(false);
    try std.testing.expect(created.header.generation != stale_generation);
    try std.testing.expectEqual(@as(u64, 0), created.header.ring_head.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), created.header.ring_tail.load(.acquire));
    try std.testing.expectEqual(created.header.block_count, created.header.free_count.load(.acquire));
}

test "segment: reclaim keeps the shared flag and clears a crashed latch lock" {
    var created = try Segment.create(.{ .name = "commz-reclaim-shared", .block_size = 1024, .block_count = 8, .ring_capacity = 4 });
    defer created.deinit();

    created.header.flags |= abi.Flags.shared;
    created.header.latch_lock.store(1, .release);
    created.header.owner_pid = 999_999_999;
    try created.reclaim(false);

    try std.testing.expect(created.header.flags & abi.Flags.shared != 0);
    try std.testing.expectEqual(@as(u32, 0), created.header.latch_lock.load(.acquire));
}

test "segment: bounded mapping admits exact size and preserves rejected fd" {
    var original = try Segment.create(.{ .name = "commz-map-budget", .block_size = 4096, .block_count = 2, .ring_capacity = 2 });
    defer original.deinit();
    var config: Config = .{ .name = "commz-map-budget", .block_size = 4096, .block_count = 2, .ring_capacity = 2, .max_mapping_bytes = original.mappedSize() - 1 };
    try std.testing.expectError(error.SegmentTooLarge, Segment.create(config));
    config.max_mapping_bytes += 1;
    var admitted = try Segment.create(config);
    defer admitted.deinit();
    const fd = std.c.dup(original.fd);
    if (fd < 0) return error.DupFailed;
    defer _ = std.c.close(fd);
    try std.testing.expectError(error.SegmentTooLarge, Segment.attachBounded(fd, original.mappedSize() - 1));
    var attached = try Segment.attachBounded(fd, original.mappedSize());
    attached.owns_fd = false;
    defer attached.deinit();
    try std.testing.expectEqual(original.totalSize(), attached.totalSize());
}

test "segment: attach rejects short and truncated files without mapping them" {
    var segment = try Segment.create(.{ .name = "attach-truncated", .block_size = 4096, .block_count = 2, .ring_capacity = 2 });
    defer segment.deinit();
    const declared = segment.totalSize();
    defer _ = std.c.ftruncate(segment.fd, @intCast(declared));
    if (std.c.ftruncate(segment.fd, abi.segment_header_bytes - 1) != 0) return error.TruncateFailed;
    try std.testing.expectError(error.InvalidHeader, Segment.attachBorrowed(segment.fd));
    if (std.c.ftruncate(segment.fd, @intCast(declared)) != 0) return error.TruncateFailed;
    if (std.c.ftruncate(segment.fd, @intCast(declared - 1)) != 0) return error.TruncateFailed;
    try std.testing.expectError(error.InvalidHeader, Segment.attachBorrowed(segment.fd));
}

test "segment: attach distinguishes an incompatible minor version" {
    var segment = try Segment.create(.{ .name = "commz-mixed-abi", .block_size = 128, .block_count = 2, .ring_capacity = 2 });
    defer segment.deinit();
    segment.header.abi_version_minor -%= 1;
    try std.testing.expectError(error.VersionMismatch, Segment.attach(segment.fd));
}
