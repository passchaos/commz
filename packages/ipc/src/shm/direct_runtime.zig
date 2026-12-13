//! Recoverable single-block handoff. Owner changes live in one atomic word.
const std = @import("std");
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const Segment = @import("segment.zig").Segment;
const Topic = @import("topic.zig").Topic;
const Received = @import("topic.zig").Received;
const owner = @import("direct_ownership.zig");
const epoch = @import("generation.zig");
pub const Actor = owner.Actor;
pub const Error = error{ InvalidState, TooManyProcesses, TooManySubscribers, StaleHandle, RefcountUnderflow, Exhausted, BorrowersAlive } || epoch.Error;
const claiming_bit: u64 = 1 << 31;

pub fn word(block: *abi.BlockHeader) *std.atomic.Value(u64) {
    return @ptrCast(@alignCast(&block.refcount));
}

pub const Gate = struct {
    segment: *Segment,
    pub fn release(self: Gate) void {
        self.segment.header.recovery_gate.store(0, .release);
    }
};
fn maintenance(segment: *Segment) Gate {
    const identity = platform.processIdentity();
    while (true) {
        if (segment.header.recovery_gate.cmpxchgStrong(0, identity, .acq_rel, .acquire) == null) return .{ .segment = segment };
        const previous = segment.header.recovery_gate.load(.acquire);
        if (previous != 0 and !platform.identityAlive(previous)) {
            if (segment.header.recovery_gate.cmpxchgStrong(previous, identity, .acq_rel, .acquire) == null) return .{ .segment = segment };
        }
        std.atomic.spinLoopHint();
    }
}

pub fn producer(segment: *Segment) Error!Actor {
    const gate = maintenance(segment);
    defer gate.release();
    _ = try recoverLocked(segment);
    const identity = segment.process_identity;
    for (segment.processSlots(), 0..) |*slot, index| {
        const existing = slot.identity.load(.acquire);
        if (existing == identity) return .{ .index = @intCast(index), .generation = slot.generation.load(.acquire), .kind = .producer };
        if (existing != 0 and platform.identityAlive(existing & ~claiming_bit)) continue;
        const generation = epoch.next(slot.generation.load(.monotonic)) catch {
            epoch.exhaust(segment.header);
            return error.GenerationExhausted;
        };
        slot.identity.store(identity | claiming_bit, .release);
        slot.active.store(0, .monotonic);
        slot.generation.store(generation, .release);
        slot.identity.store(identity, .release);
        segment.process_index.store(@intCast(index), .release);
        return .{ .index = @intCast(index), .generation = generation, .kind = .producer };
    }
    return error.TooManyProcesses;
}

fn live(segment: *Segment, actor: Actor) bool {
    if (actor.kind == .producer) {
        const slot = &segment.processSlots()[actor.index];
        if (slot.generation.load(.acquire) != actor.generation) return false;
        return platform.identityAlive(slot.identity.load(.acquire) & ~claiming_bit);
    }
    if (actor.index != 0) return false;
    const slot = &segment.subscriberSlots()[0];
    if (slot.generation.load(.acquire) != actor.generation) return false;
    return platform.identityAlive(@atomicLoad(u64, &slot.owner_identity, .acquire));
}

pub fn resetBlock(segment: *Segment, block: *abi.BlockHeader, expected: u64) bool {
    const counter: ?*std.atomic.Value(u64) = if (segment.header.flags & abi.Flags.no_stats == 0) &segment.header.free_count else null;
    return returnBlock(block, expected, counter);
}

inline fn returnBlock(block: *abi.BlockHeader, expected: u64, counter: ?*std.atomic.Value(u64)) bool {
    // Return the exact ownership word atomically. Generation changes belong
    // to the next allocation, while that producer exclusively owns the block.
    // The live token/producer or the maintenance gate excludes another owner
    // until this CAS. Account the free block before exposing it: a crash after
    // the CAS then leaves no outstanding counter update, and repair is
    // idempotent if allocation died before clearing the old count.
    if (counter) |free_count| free_count.store(1, .release);
    if (word(block).cmpxchgStrong(expected, 0, .acq_rel, .acquire) != null) return false;
    return true;
}

fn slotAlive(slot: *abi.SubscriberSlot) bool {
    const state = slot.state.load(.acquire);
    if (state == abi.subscriber_free) return false;
    if (abi.subscriberState(state) == abi.subscriber_claiming) return platform.processAlive(state >> 3);
    const identity = @atomicLoad(u64, &slot.owner_identity, .acquire);
    return if (identity != 0) platform.identityAlive(identity) else platform.processAlive(slot.pid);
}

pub fn reclaimGuard(segment: *Segment) Error!Gate {
    const gate = maintenance(segment);
    errdefer gate.release();
    const block: *abi.BlockHeader = @ptrCast(@alignCast(segment.memory.ptr + segment.header.data_offset));
    const parsed = owner.decode(word(block).load(.acquire)) catch return error.InvalidState;
    if (parsed.actor) |actor| if (live(segment, actor)) return error.BorrowersAlive;
    if (slotAlive(&segment.subscriberSlots()[0])) return error.BorrowersAlive;
    return gate;
}

fn recoverLocked(segment: *Segment) Error!usize {
    const block: *abi.BlockHeader = @ptrCast(@alignCast(segment.memory.ptr + segment.header.data_offset));
    const current = word(block).load(.acquire);
    const parsed = owner.decode(current) catch return error.InvalidState;
    var recovered: usize = 0;
    if (parsed.actor) |actor| {
        if (!live(segment, actor) and resetBlock(segment, block, current)) recovered += 1;
    }
    const slot = &segment.subscriberSlots()[0];
    const state = slot.state.load(.acquire);
    if (state != abi.subscriber_free) {
        if (!slotAlive(slot)) {
            @atomicStore(u64, &slot.owner_identity, 0, .release);
            slot.pid = 0;
            slot.state.store(abi.subscriber_free, .release);
            segment.header.subscriber_count.store(0, .release);
            _ = segment.header.membership_epoch.fetchAdd(1, .acq_rel);
        }
    }
    return recovered;
}

pub fn recover(segment: *Segment) Error!usize {
    const gate = maintenance(segment);
    defer gate.release();
    return recoverLocked(segment);
}

pub fn queueActor(segment: *Segment) ?Actor {
    const slot = &segment.subscriberSlots()[0];
    if (slot.state.load(.acquire) != abi.subscriber_active) return null;
    const generation = slot.generation.load(.acquire);
    if (generation == 0 or slot.state.load(.acquire) != abi.subscriber_active) return null;
    return .{ .index = 0, .generation = generation, .kind = .consumer };
}

pub const Token = struct {
    topic: *Topic align(std.atomic.cache_line),
    actor: Actor,
    block: *abi.BlockHeader,
    slot: *abi.SubscriberSlot,
    payload: [*]const u8,
    capacity: u64,
    segment_id: u32,
    offset: u64,
    held_word: u64,
    free_count: ?*std.atomic.Value(u64),
    /// Outstanding references owned by the application (a taken sample plus
    /// any retained views). Atomic so the lock-free take/release fast paths
    /// can reject a busy token without the mutex.
    references: std.atomic.Value(usize) = .init(0),
    generation: std.atomic.Value(u32) = .init(0),
    closing: std.atomic.Value(bool) = .init(false),
    mutex: std.atomic.Mutex = .unlocked,

    pub fn create(topic: *Topic) (Error || std.mem.Allocator.Error)!*Token {
        const token = try topic.allocator.create(Token);
        errdefer topic.allocator.destroy(token);
        const gate = maintenance(&topic.segment);
        defer gate.release();
        _ = try recoverLocked(&topic.segment);
        const slot = &topic.segment.subscriberSlots()[0];
        if (slot.state.load(.acquire) != abi.subscriber_free) return error.TooManySubscribers;
        // Rejoining cannot overtake a producer that already captured the old
        // consumer epoch. Initial subscription before first publication is valid.
        const block = topic.arena.directBlock();
        const block_state = owner.decode(word(block).load(.acquire)) catch return error.InvalidState;
        if (slot.generation.load(.acquire) != 0 and block_state.state == .loaned) return error.TooManySubscribers;
        const generation = epoch.next(slot.generation.load(.monotonic)) catch {
            epoch.exhaust(topic.header);
            return error.GenerationExhausted;
        };
        slot.state.store(abi.claimingState(platform.pid()), .release);
        slot.generation.store(generation, .release);
        slot.pid = platform.pid();
        @atomicStore(u64, &slot.owner_identity, platform.processIdentity(), .release);
        slot.state.store(abi.subscriber_active, .release);
        topic.header.subscriber_count.store(1, .release);
        _ = topic.header.membership_epoch.fetchAdd(1, .acq_rel);
        const actor: Actor = .{ .index = 0, .generation = generation, .kind = .consumer };
        token.* = .{
            .topic = topic,
            .actor = actor,
            .block = block,
            .slot = slot,
            .payload = topic.arena.payloadAtConst(topic.header.data_offset, 0).ptr,
            .capacity = topic.arena.payloadCapacity(),
            .segment_id = topic.segmentId(),
            .offset = topic.header.data_offset,
            .held_word = owner.encode(.reading, actor) catch unreachable,
            .free_count = if (topic.header.flags & abi.Flags.no_stats == 0) &topic.header.free_count else null,
        };
        _ = topic.borrower_count.fetchAdd(1, .monotonic);
        return token;
    }
    fn lock(self: *Token) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    fn valid(self: *Token, handle: abi.MessageHandle) bool {
        const generation = self.generation.load(.acquire);
        return handle.segment_id == self.segment_id and handle.offset == self.offset and
            handle.length <= self.capacity and handle.generation == generation and
            @as(u32, @truncate(self.block.generation.load(.acquire))) == generation;
    }
    /// Try the single-CAS handoff. Returns the handle, null when the block is
    /// not published for this consumer, or falls through to the locked path
    /// when a retained view or teardown owns the token.
    fn takeFast(self: *Token, probe: u64, parsed: owner.Decoded) Error!?abi.MessageHandle {
        if (self.closing.load(.acquire)) return null;
        if (self.references.load(.monotonic) != 0) return null;
        if (parsed.actor) |actor| {
            if (!std.meta.eql(actor, self.actor)) return error.StaleHandle;
        }
        if (self.slot.generation.load(.acquire) != self.actor.generation) return error.StaleHandle;
        const block = self.block;
        // The exact published word is the compare value: a stale epoch, a
        // concurrent taker or recovery makes the CAS fail without touching
        // the block.
        if (word(block).cmpxchgStrong(probe, self.held_word, .acq_rel, .acquire) != null) return null;
        self.references.store(1, .monotonic);
        self.generation.store(@truncate(block.generation.load(.acquire)), .release);
        const length = block.payload_len.load(.acquire);
        if (length > self.capacity) {
            self.references.store(0, .monotonic);
            _ = resetBlock(&self.topic.segment, block, self.held_word);
            return error.InvalidState;
        }
        return .{
            .segment_id = self.segment_id,
            .generation = self.generation.load(.acquire),
            .offset = self.offset,
            .length = length,
        };
    }
    pub fn take(self: *Token) Error!?abi.MessageHandle {
        // Empty probes dominate spinning readers. Only a published word needs
        // the local mutex that serializes take with retained-view teardown.
        const block = self.block;
        const probe = word(block).load(.acquire);
        const probe_state = owner.decode(probe) catch return error.InvalidState;
        if (probe_state.state != .published) return null;
        // The producer wrote the payload before its release store, so the
        // bytes cannot change until this consumer releases the block. Start
        // fetching the payload line while the owner-word claim is in flight.
        @prefetch(self.payload, .{ .rw = .read, .locality = 3, .cache = .data });
        if (try self.takeFast(probe, probe_state)) |handle| return handle;
        self.lock();
        defer self.mutex.unlock();
        if (self.closing.load(.acquire)) return error.InvalidState;
        if (self.slot.generation.load(.acquire) != self.actor.generation) return error.StaleHandle;
        if (self.references.load(.monotonic) != 0) return null;
        const current = word(block).load(.acquire);
        const parsed = owner.decode(current) catch return error.InvalidState;
        if (parsed.state != .published) return null;
        if (parsed.actor) |actor| {
            if (!std.meta.eql(actor, self.actor)) return error.StaleHandle;
        }
        const held = self.held_word;
        // This live subscriber slot excludes reset/reuse; the token mutex
        // excludes another take or detach. Dead-owner recovery cannot clear
        // a word belonging to this epoch, including its queued state.
        word(block).store(held, .release);
        self.references.store(1, .monotonic);
        self.generation.store(@truncate(block.generation.load(.acquire)), .release);
        const length = block.payload_len.load(.acquire);
        if (length > self.capacity) {
            self.references.store(0, .monotonic);
            _ = resetBlock(&self.topic.segment, block, held);
            return error.InvalidState;
        }
        return .{ .segment_id = self.segment_id, .generation = self.generation.load(.acquire), .offset = self.offset, .length = length };
    }
    pub fn receive(self: *Token) Error!?Received {
        const handle = (try self.take()) orelse return null;
        return .{ .topic = self.topic, .handle = handle, .payload = self.payload[0..@intCast(handle.length)], .kind = .data, .flags = 0, .timestamp_ns = 0, .block = self.block, .direct_token = self };
    }
    pub fn retain(self: *Token, handle: abi.MessageHandle) Error!void {
        self.lock();
        defer self.mutex.unlock();
        if (self.references.load(.monotonic) == 0 or !self.valid(handle)) return error.StaleHandle;
        _ = self.references.fetchAdd(1, .monotonic);
    }
    pub fn release(self: *Token, handle: abi.MessageHandle) void {
        // Fast path: claim the last reference before returning the block, so
        // a concurrent retain either wins first (CAS fails, locked path) or
        // observes zero and rejects the stale handle.
        if (!self.closing.load(.acquire) and self.valid(handle) and
            self.references.cmpxchgStrong(1, 0, .acq_rel, .acquire) == null)
        {
            if (returnBlock(self.block, self.held_word, self.free_count)) return;
            // Recovery or another owner changed the block word; restore the
            // reference and let the locked path report the stale handle.
            self.references.store(1, .release);
        }
        self.lock();
        const refs = self.references.load(.monotonic);
        if (refs == 0 or !self.valid(handle)) {
            self.mutex.unlock();
            return;
        }
        if (self.references.fetchSub(1, .acq_rel) == 1) {
            _ = returnBlock(self.block, self.held_word, self.free_count);
        }
        const should_destroy = self.closing.load(.acquire) and self.references.load(.acquire) == 0;
        self.mutex.unlock();
        if (should_destroy) self.destroy();
    }
    pub fn close(self: *Token) void {
        self.lock();
        self.closing.store(true, .release);
        const slot = &self.topic.segment.subscriberSlots()[0];
        slot.state.store(abi.subscriber_retired, .release);
        const should_destroy = self.references.load(.acquire) == 0;
        self.mutex.unlock();
        if (should_destroy) self.destroy();
    }
    fn destroy(self: *Token) void {
        const topic = self.topic;
        const gate = maintenance(&topic.segment);
        const slot = &topic.segment.subscriberSlots()[0];
        const block = topic.arena.directBlock();
        const current = word(block).load(.acquire);
        const parsed = owner.decode(current) catch unreachable;
        if (parsed.state == .published and parsed.actor != null and std.meta.eql(parsed.actor.?, self.actor)) _ = resetBlock(&topic.segment, block, current);
        if (slot.generation.load(.acquire) == self.actor.generation) {
            @atomicStore(u64, &slot.owner_identity, 0, .release);
            slot.pid = 0;
            slot.state.store(abi.subscriber_free, .release);
            topic.header.subscriber_count.store(0, .release);
            _ = topic.header.membership_epoch.fetchAdd(1, .acq_rel);
        }
        gate.release();
        _ = topic.borrower_count.fetchSub(1, .release);
        topic.allocator.destroy(self);
    }
};
