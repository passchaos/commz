//! Allocation-free operation scopes and exclusive, recoverable maintenance.
//! The gate is idle during normal traffic. Maintenance drains live operations
//! and clears unfinished counts only for processes whose identity is dead.
const std = @import("std");
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const ownership = @import("ownership.zig");
const epoch = @import("generation.zig");

pub const Error = error{ TooManyProcesses, OperationNestingTooDeep, BusyMaintenance };
const max_scopes = 8;
const no_slot = std.math.maxInt(u32);

const Frame = struct {
    header: *abi.SegmentHeader,
    identity: u64,
    slot: ?*abi.ProcessSlot,
    memory: [*]u8,
    processes: *[abi.max_processes]abi.ProcessSlot,
    depth: u32 = 1,
    maintenance: bool = false,
    paused: bool = false,
    recovered: usize = 0,
};
threadlocal var frames: [max_scopes]Frame = undefined;
threadlocal var frame_count: usize = 0;

pub const Guard = struct {
    index: usize = 0,
    kind: enum { none, data, maintenance, paused_maintenance } = .none,

    pub fn deinit(self: *Guard) void {
        if (self.kind == .none) return;
        const frame = &frames[self.index];
        switch (self.kind) {
            .data => {
                frame.depth -= 1;
                if (frame.depth == 0) {
                    std.debug.assert(self.index + 1 == frame_count);
                    if (!frame.maintenance) _ = frame.slot.?.active.fetchSub(1, .release);
                    frame_count -= 1;
                }
            },
            .maintenance => {
                std.debug.assert(frame.depth == 1 and self.index + 1 == frame_count);
                frame.header.recovery_gate.store(0, .release);
                frame_count -= 1;
            },
            .paused_maintenance => {
                frame.maintenance = false;
                frame.header.recovery_gate.store(0, .release);
                start(frame.header, frame.slot.?, frame.memory, frame.processes);
                frame.paused = false;
            },
            .none => unreachable,
        }
        self.kind = .none;
    }
};

fn enabled(segment: anytype) bool {
    return segment.header.flags & abi.Flags.recover_borrowers != 0;
}

fn find(segment: anytype) ?usize {
    for (frames[0..frame_count], 0..) |*frame, index| {
        if (frame.header == segment.header or
            (frame.header.segment_id == segment.header.segment_id and frame.header.generation == segment.header.generation)) return index;
    }
    return null;
}

fn start(header: *abi.SegmentHeader, slot: *abi.ProcessSlot, memory: [*]u8, processes: *[abi.max_processes]abi.ProcessSlot) void {
    while (true) {
        while (header.recovery_gate.load(.acquire) != 0) {
            const owner = header.recovery_gate.load(.acquire);
            if (owner != 0 and !platform.identityAlive(owner)) {
                const recovered = acquireRaw(header, processes, slot.identity.load(.acquire));
                _ = repairRaw(header, memory, processes, recovered.dead_owner, true);
                header.recovery_gate.store(0, .release);
            }
            std.atomic.spinLoopHint();
        }
        _ = slot.active.fetchAdd(1, .acq_rel);
        if (header.recovery_gate.load(.acquire) == 0) return;
        _ = slot.active.fetchSub(1, .release);
    }
}

pub fn enter(segment: anytype) Error!Guard {
    if (!enabled(segment)) return .{};
    if (find(segment)) |index| {
        frames[index].depth += 1;
        return .{ .index = index, .kind = .data };
    }
    if (frame_count == max_scopes) return error.OperationNestingTooDeep;
    const index = try register(segment);
    const slot = &segment.processSlots()[index];
    start(segment.header, slot, segment.memory.ptr, segment.processSlots());
    const frame_index = frame_count;
    frames[frame_index] = .{ .header = segment.header, .identity = segment.process_identity, .slot = slot, .memory = segment.memory.ptr, .processes = segment.processSlots() };
    frame_count += 1;
    return .{ .index = frame_index, .kind = .data };
}

const Acquired = struct { dead_owner: u64 = 0, dead_operations: bool = false };

fn acquireRaw(header: *abi.SegmentHeader, processes: *[abi.max_processes]abi.ProcessSlot, identity: u64) Acquired {
    var result: Acquired = .{};
    while (true) {
        const owner = header.recovery_gate.load(.acquire);
        if (owner == 0 or !platform.identityAlive(owner)) {
            if (header.recovery_gate.cmpxchgStrong(owner, identity, .acq_rel, .acquire) == null) {
                result.dead_owner = owner;
                break;
            }
        }
        std.atomic.spinLoopHint();
    }
    for (processes) |*slot| {
        while (slot.active.load(.acquire) != 0) {
            const owner = slot.identity.load(.acquire);
            if (!platform.identityAlive(owner)) {
                slot.active.store(0, .release);
                result.dead_operations = true;
                break;
            }
            std.atomic.spinLoopHint();
        }
    }
    return result;
}

pub fn maintenance(segment: anytype) Error!Guard {
    if (!enabled(segment)) return .{};
    if (find(segment)) |index| {
        if (!frames[index].maintenance) return error.BusyMaintenance;
        frames[index].depth += 1;
        return .{ .index = index, .kind = .data };
    }
    if (frame_count == max_scopes) return error.OperationNestingTooDeep;
    const acquired = acquireRaw(segment.header, segment.processSlots(), segment.process_identity);
    const recovered = if (acquired.dead_owner != 0 or acquired.dead_operations)
        repairRaw(segment.header, segment.memory.ptr, segment.processSlots(), acquired.dead_owner, true)
    else
        0;
    const index = frame_count;
    frames[index] = .{ .header = segment.header, .identity = segment.process_identity, .slot = null, .maintenance = true, .memory = segment.memory.ptr, .processes = segment.processSlots(), .recovered = recovered };
    frame_count += 1;
    return .{ .index = index, .kind = .maintenance };
}

/// A caller waiting on a dead retention owner has not acquired that lock.
/// Park its operation while maintenance runs, then resume through the gate.
pub fn pauseAndMaintain(segment: anytype) Error!Guard {
    if (!enabled(segment)) return .{};
    const index = find(segment) orelse return maintenance(segment);
    const frame = &frames[index];
    if (frame.maintenance) {
        frame.depth += 1;
        return .{ .index = index, .kind = .data };
    }
    std.debug.assert(!frame.paused);
    _ = frame.slot.?.active.fetchSub(1, .release);
    frame.paused = true;
    const acquired = acquireRaw(segment.header, segment.processSlots(), segment.process_identity);
    if (acquired.dead_owner != 0 or acquired.dead_operations) frame.recovered += repairRaw(segment.header, segment.memory.ptr, segment.processSlots(), acquired.dead_owner, true);
    frame.maintenance = true;
    return .{ .index = index, .kind = .paused_maintenance };
}

pub fn register(segment: anytype) Error!u32 {
    const cached = segment.process_index.load(.acquire);
    const slots = segment.processSlots();
    const identity = segment.process_identity;
    if (cached != no_slot and slots[cached].identity.load(.acquire) == identity) return cached;
    var attempt: u32 = 0;
    while (attempt < 2) : (attempt += 1) {
        for (slots, 0..) |*slot, index| {
            const previous = slot.identity.load(.acquire);
            if (previous == identity or (previous == 0 and
                slot.identity.cmpxchgStrong(0, identity, .acq_rel, .acquire) == null))
            {
                const value: u32 = @intCast(index);
                segment.process_index.store(value, .release);
                return value;
            }
            if (slot.identity.load(.acquire) == identity) {
                const value: u32 = @intCast(index);
                segment.process_index.store(value, .release);
                return value;
            }
        }
        var guard = try maintenance(segment);
        defer guard.deinit();
        recoverRetentionOwner(segment);
        for (slots) |*slot| {
            const owner = slot.identity.load(.acquire);
            if (owner != 0 and !platform.identityAlive(owner)) {
                slot.active.store(0, .release);
                slot.identity.store(0, .release);
            }
        }
    }
    return error.TooManyProcesses;
}

pub fn ownerAlive(segment: anytype, token: u32) bool {
    if (token == 0 or token > abi.max_processes) return false;
    return platform.identityAlive(segment.processSlots()[token - 1].identity.load(.acquire));
}

pub fn recoverRetentionOwner(segment: anytype) void {
    const header = segment.header;
    const token = header.latch_lock.load(.acquire);
    if (token == 0 or ownerAlive(segment, token)) return;
    // Incomplete retention metadata is never used to release an arbitrary
    // history reference. Preserve held payloads and require replacement of
    // this generation; its unrecorded history references retire with it.
    header.latched_offset.store(0, .release);
    header.latched_generation.store(0, .release);
    header.latched_length.store(0, .release);
    header.history_count.store(0, .release);
    header.history_head.store(0, .release);
    _ = @atomicRmw(u32, &header.flags, .Or, abi.Flags.stale, .acq_rel);
    header.latch_lock.store(0, .release);
}

/// Called only while new operations are excluded and all live operations
/// have drained. Held views remain represented by their canonical bits.
pub fn recoverQuiescent(segment: anytype) usize {
    if (!enabled(segment)) return 0;
    const index = find(segment) orelse unreachable;
    std.debug.assert(frames[index].maintenance);
    const earlier = frames[index].recovered;
    frames[index].recovered = 0;
    return earlier + repairRaw(segment.header, segment.memory.ptr, segment.processSlots(), 0, false);
}

fn repairRaw(header: *abi.SegmentHeader, memory: [*]u8, processes: *[abi.max_processes]abi.ProcessSlot, dead_gate: u64, force: bool) usize {
    const slots: [*]abi.SubscriberSlot = @ptrCast(@alignCast(memory + header.subscriber_offset));
    var reaped: usize = 0;
    for (slots[0..header.max_subscribers], 0..) |*slot, index| {
        if (epoch.retiredSlot(slot)) continue;
        const raw_state = slot.state.load(.acquire);
        const state = abi.subscriberState(raw_state);
        if (state == abi.subscriber_free) continue;
        const embedded = if (state == abi.subscriber_claiming) raw_state >> 3 else 0;
        const pid = if (embedded != 0) embedded else slot.pid;
        const identity = slot.owner_identity;
        var alive = if (identity != 0 and @as(u32, @truncate(identity)) == pid)
            platform.identityAlive(identity)
        else
            pid != 0 and platform.processAlive(pid);
        if (identity == 0 and state == abi.subscriber_claiming) {
            if (dead_gate != 0 and @as(u32, @truncate(dead_gate)) == pid) alive = false;
            for (processes) |*process| {
                const owner = process.identity.load(.acquire);
                if (owner != 0 and @as(u32, @truncate(owner)) == pid and !platform.identityAlive(owner)) alive = false;
            }
        }
        if (alive) continue;
        slot.state.store(abi.subscriber_detaching, .release);
        var block_index: u64 = 0;
        while (block_index < header.block_count) : (block_index += 1) {
            const block: *abi.BlockHeader = @ptrCast(@alignCast(memory + header.data_offset + block_index * header.block_size));
            const refs: *ownership.References = @ptrCast(@alignCast(&block.refcount));
            _ = refs.reapOwner(@intCast(index)) catch false;
        }
        const ring: [*]abi.RingSlot = @ptrCast(@alignCast(memory + header.ring_offset + index * header.ring_capacity * @sizeOf(abi.RingSlot)));
        var ring_index: u64 = 0;
        while (ring_index < header.ring_capacity) : (ring_index += 1) {
            ring[ring_index] = abi.RingSlot.initEmpty();
            ring[ring_index].seq.store(ring_index, .release);
        }
        slot.inflight.store(0, .release);
        slot.consumer_inflight.store(0, .release);
        slot.ring_head.store(0, .release);
        slot.ring_tail.store(0, .release);
        const next = epoch.next(slot.generation.load(.monotonic)) catch {
            epoch.retireSlot(header, slot);
            reaped += 1;
            continue;
        };
        slot.generation.store(next, .release);
        slot.owner_identity = 0;
        slot.pid = 0;
        slot.state.store(abi.subscriber_free, .release);
        reaped += 1;
    }
    if (reaped != 0 or force) {
        // A last release may have cleared its bit before returning the block
        // to the intrusive free list. Quiescence makes every zero-reference
        // block identifiable without racing a live allocator or releaser.
        var first: u64 = 0;
        var previous: ?*abi.BlockHeader = null;
        var free: u64 = 0;
        var index: u64 = 0;
        while (index < header.block_count) : (index += 1) {
            const offset = header.data_offset + index * header.block_size;
            const block: *abi.BlockHeader = @ptrCast(@alignCast(memory + offset));
            const refs: *ownership.References = @ptrCast(@alignCast(&block.refcount));
            if (refs.count() != 0) continue;
            if (block.generation.load(.monotonic) == epoch.retired_block) continue;
            const next = epoch.advanceBlock(header, block, block.generation.load(.monotonic)) orelse continue;
            block.generation.store(next, .release);
            refs.value.store(0, .release);
            block.next_free.store(0, .monotonic);
            if (previous) |old| old.next_free.store(offset, .monotonic) else first = offset;
            previous = block;
            free += 1;
        }
        const old_head = header.free_head.load(.monotonic);
        const next_tag = ((old_head >> abi.free_list_offset_bits) +% 1) << abi.free_list_offset_bits;
        header.free_head.store(next_tag | first, .release);
        header.free_count.store(free, .release);
        var active: u32 = 0;
        for (slots[0..header.max_subscribers]) |*slot| {
            if (slot.state.load(.acquire) == abi.subscriber_active) active += 1;
        }
        header.subscriber_count.store(active, .release);
        _ = header.membership_epoch.fetchAdd(1, .acq_rel);
    }
    return reaped;
}
