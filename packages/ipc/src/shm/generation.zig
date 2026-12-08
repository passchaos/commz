//! Finite handle epochs. Retired blocks never return to an allocator pool.
const std = @import("std");
const abi = @import("../abi.zig");
const ownership = @import("ownership.zig");
pub const Error = error{GenerationExhausted};
pub const retired_block: u64 = std.math.maxInt(u64);

pub fn next(current: u64) Error!u32 {
    if (current >= std.math.maxInt(u32)) return error.GenerationExhausted;
    return @intCast(current + 1);
}

pub fn exhaust(header: *abi.SegmentHeader) void {
    _ = @atomicRmw(u32, &header.flags, .Or, abi.Flags.stale | abi.Flags.generation_exhausted, .acq_rel);
}

pub inline fn exhausted(header: *const abi.SegmentHeader) bool {
    return @atomicLoad(u32, &header.flags, .acquire) & abi.Flags.generation_exhausted != 0;
}

pub fn retiredSlot(slot: *const abi.SubscriberSlot) bool {
    return slot.generation.load(.acquire) == std.math.maxInt(u32) and
        slot.state.load(.acquire) == abi.subscriber_retired and
        slot.pid == 0 and slot.owner_identity == 0;
}

pub fn retireSlot(header: *abi.SegmentHeader, slot: *abi.SubscriberSlot) void {
    slot.owner_identity = 0;
    slot.pid = 0;
    slot.state.store(abi.subscriber_retired, .release);
    exhaust(header);
    _ = header.membership_epoch.fetchAdd(1, .acq_rel);
}

pub fn retire(header: *abi.SegmentHeader, block: *abi.BlockHeader) void {
    block.generation.store(retired_block, .release);
    if (header.flags & abi.Flags.recover_direct == 0) {
        if (header.flags & abi.Flags.recover_borrowers != 0) {
            const refs: *ownership.References = @ptrCast(@alignCast(&block.refcount));
            refs.value.store(ownership.retired_word, .release);
        } else block.state.store(@intFromEnum(abi.BlockState.taken), .release);
    }
    exhaust(header);
}

/// Caller has the last reference (or exclusive unpublished loan ownership).
pub inline fn advanceBlock(header: *abi.SegmentHeader, block: *abi.BlockHeader, current: u64) ?u32 {
    return next(current) catch {
        retire(header, block);
        return null;
    };
}

pub fn validateReset(segment: anytype) Error!void {
    const header = segment.header;
    if (exhausted(header) or header.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
    const flat_spsc = header.flags & (abi.Flags.flat_free | abi.Flags.spsc) == (abi.Flags.flat_free | abi.Flags.spsc);
    const generations = segment.generations();
    for (0..@intCast(header.block_count)) |index| {
        const block: *abi.BlockHeader = @ptrCast(@alignCast(segment.memory.ptr + header.data_offset + @as(u64, index) * header.block_size));
        const current = if (flat_spsc) generations[index] else block.generation.load(.acquire);
        _ = try next(current);
    }
    if (header.flags & (abi.Flags.fanout | abi.Flags.recover_direct) != 0) {
        for (segment.subscriberSlots()[0..header.max_subscribers]) |*slot| _ = try next(slot.generation.load(.acquire));
    }
    if (header.flags & (abi.Flags.recover_borrowers | abi.Flags.recover_direct) != 0) {
        for (segment.processSlots()) |*row| _ = try next(row.generation.load(.acquire));
    }
}
