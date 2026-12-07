//! Recoverable fan-out queues. Queue and held bits are independent references.
const std = @import("std");
const abi = @import("../abi.zig");
const qos = @import("../core/qos.zig");
const Arena = @import("allocator.zig").Arena;
const topic_mod = @import("topic.zig");
const RingEntry = @import("ring.zig").Entry;

pub fn releaseQueue(topic: *topic_mod.Topic, index: u32, handle: abi.MessageHandle) void {
    const block = topic.arena.validate(handle) catch return;
    if (Arena.references(block).releaseQueue(index) catch false) {
        topic.arena.recycleBlock(block, handle) catch {};
    }
}

pub fn hasHeld(topic: *topic_mod.Topic, index: u32) bool {
    var block_index: u64 = 0;
    while (block_index < topic.header.block_count) : (block_index += 1) {
        const block = (topic.arena.blockAtIndex(block_index) catch unreachable);
        if (Arena.references(block).hasOwner(index)) return true;
    }
    return false;
}

/// Ring pop is not needed to find references: queued bits remain attributable
/// even if the consumer exits between pop and transferToOwner.
pub fn reap(topic: *topic_mod.Topic, index: u32) void {
    var block_index: u64 = 0;
    while (block_index < topic.header.block_count) : (block_index += 1) {
        const offset = topic.header.data_offset + block_index * topic.header.block_size;
        const block = (topic.arena.blockAtIndex(block_index) catch unreachable);
        const handle: abi.MessageHandle = .{
            .segment_id = topic.segmentId(),
            .generation = @truncate(block.generation.load(.acquire)),
            .offset = offset,
            .length = 0,
        };
        if (Arena.references(block).reapOwner(index) catch false) {
            topic.arena.recycleBlock(block, handle) catch {};
        }
    }
}

pub fn publish(publisher: *topic_mod.Publisher, sample: ?*topic_mod.Loan, entry: *const RingEntry) topic_mod.Error!topic_mod.PublishResult {
    const topic = publisher.topic;
    if (topic.header.membership_epoch.load(.acquire) != publisher.slot_snapshot_word) publisher.refreshSlotSnapshot();
    const slots = topic.segment.subscriberSlots();
    var owners: u16 = 0;
    for (publisher.slot_snapshot[0..publisher.slot_snapshot_count]) |index| {
        if (slots[index].state.load(.acquire) == abi.subscriber_active) owners |= @as(u16, 1) << @as(u4, @intCast(index));
    }
    const block = if (sample) |loan| loan.block orelse try topic.arena.validate(entry.handle) else try topic.arena.validate(entry.handle);
    Arena.references(block).reserveQueues(owners) catch return error.InvalidState;
    var delivered: usize = 0;
    var dropped: usize = 0;
    for (publisher.slot_snapshot[0..publisher.slot_snapshot_count], 0..) |index, position| {
        if (owners & (@as(u16, 1) << @as(u4, @intCast(index))) == 0) continue;
        var ring = publisher.fanout_rings[position];
        if (topic.compact_ring) {
            if (publisher.pushFanoutCompact(index, ring, entry.handle)) {
                delivered += 1;
                continue;
            }
        } else {
            var pushed = true;
            ring.tryPush(entry) catch {
                pushed = false;
                const policy: qos.OverflowPolicy = @enumFromInt(slots[index].overflow);
                if (policy == .drop_oldest) {
                    if (ring.tryPop()) |old| {
                        if (old.kind != .inline_payload) releaseQueue(topic, index, old.handle);
                        ring.tryPush(entry) catch {
                            releaseQueue(topic, index, entry.handle);
                            dropped += 1;
                            continue;
                        };
                        pushed = true;
                    }
                }
            };
            if (pushed) {
                delivered += 1;
                continue;
            }
        }
        releaseQueue(topic, index, entry.handle);
        dropped += 1;
    }
    // Preserve the loan reference until history/latch retention and wakeup
    // finish; a fast subscriber cannot free it before that bookkeeping.
    if (publisher.slot_snapshot_count == 0 or delivered > 0) publisher.recordHistory(entry.handle);
    if (delivered > 0 or publisher.slot_snapshot_count == 0) topic.notePublished(entry.handle, entry.timestamp_ns);
    topic.arena.releaseBlock(block, entry.handle) catch {};
    if (sample) |loan| loan.state = if (delivered > 0 or publisher.slot_snapshot_count == 0) .published else .dropped;
    if (dropped > 0 or publisher.slot_snapshot_count == 0) _ = topic.header.dropped_count.fetchAdd(@max(dropped, 1), .acq_rel);
    return if (delivered > 0 or publisher.slot_snapshot_count == 0) .published else .dropped_newest;
}

/// Preserve one ring reservation/head store per subscriber and one free-list
/// batch release. Each block retains a publisher reference until wakeup.
pub fn publishBatch(publisher: *topic_mod.Publisher, loans: []topic_mod.Loan, timestamp: u64, comptime trusted: bool) topic_mod.Error!usize {
    const topic = publisher.topic;
    if (topic.header.membership_epoch.load(.acquire) != publisher.slot_snapshot_word) publisher.refreshSlotSnapshot();
    const active = publisher.slot_snapshot_count;
    if (active == 0) {
        if (!trusted) try publisher.validateFanoutBatch(loans, loans.len);
        for (loans) |*pending| {
            topic.arena.release(pending.handle) catch {};
            pending.state = .dropped;
        }
        _ = topic.header.dropped_count.fetchAdd(loans.len, .acq_rel);
        return loans.len;
    }
    const slots = topic.segment.subscriberSlots();
    var owners: u16 = 0;
    for (publisher.slot_snapshot[0..active]) |index| {
        if (slots[index].state.load(.acquire) != abi.subscriber_active) return error.InvalidState;
        owners |= @as(u16, 1) << @as(u4, @intCast(index));
    }
    var count: usize = @min(loans.len, 128);
    for (publisher.slot_snapshot[0..active], 0..) |index, position| {
        var ring = publisher.fanout_rings[position];
        const pos = ring.head.load(.monotonic);
        const capacity = ring.logicalCapacity();
        if (!publisher.fanout_cache_valid[index]) {
            publisher.fanout_tail_cache[index] = ring.tail.load(.acquire);
            publisher.fanout_cache_valid[index] = true;
        }
        if (pos -% publisher.fanout_tail_cache[index] >= capacity) publisher.fanout_tail_cache[index] = ring.tail.load(.acquire);
        const used = pos -% publisher.fanout_tail_cache[index];
        if (used >= capacity) return 0;
        count = @min(count, @as(usize, @intCast(capacity - used)));
    }
    if (!trusted) try publisher.validateFanoutBatch(loans, count);
    var handles: [128]abi.MessageHandle = undefined;
    var blocks: [128]*abi.BlockHeader = undefined;
    for (loans[0..count], 0..) |pending, index| {
        const block = pending.block orelse return error.InvalidState;
        topic.arena.markPublishedWithQueues(block, pending.handle, owners);
        handles[index] = pending.handle;
        blocks[index] = block;
    }
    for (publisher.slot_snapshot[0..active], 0..) |_, position| {
        var ring = publisher.fanout_rings[position];
        if (topic.compact_ring) {
            const pos = ring.head.load(.monotonic);
            for (handles[0..count], 0..) |handle, index| ring.writeCompactHandle(pos + index, handle);
            ring.head.store(pos + count, .release);
        } else {
            const pushed = ring.tryPushBlockBatch(handles[0..count], timestamp, topic.inline_max_bytes != 0, topic.needsTimestamp());
            std.debug.assert(pushed == count);
        }
    }
    for (loans[0..count]) |*pending| {
        pending.state = .published;
        if (topic.header.history_depth != 0) publisher.recordHistory(pending.handle);
    }
    topic.notePublished(loans[0].handle, timestamp);
    _ = topic.arena.releaseBlocks(blocks[0..count], handles[0..count]);
    return count;
}
