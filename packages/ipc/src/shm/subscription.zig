//! Subscriber claim, history replay, retirement and dead-process recovery.
const std = @import("std");
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const topic_mod = @import("topic.zig");
const Topic = topic_mod.Topic;
const Subscriber = topic_mod.Subscriber;
const Error = topic_mod.Error;
const Arena = @import("allocator.zig").Arena;
const Ring = @import("ring.zig").Ring;
const borrower_mod = @import("borrower.zig");
const fanout_ownership = @import("fanout_ownership.zig");
const operation = @import("operation.zig");
const epoch = @import("generation.zig");

pub fn subscribe(self: *Topic) Error!Subscriber {
    if (!self.fanout) return self.subscriber();
    var maintenance_guard = try operation.maintenance(&self.segment);
    defer maintenance_guard.deinit();
    if (self.arena.recoverable) _ = try operation.register(&self.segment);

    const slots = self.segment.subscriberSlots();
    const owner_pid = platform.pid();
    const claiming = if (self.arena.recoverable) abi.claimingState(owner_pid) else abi.subscriber_claiming;
    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        var index: u32 = 0;
        while (index < self.max_subscribers) : (index += 1) {
            const slot = &slots[index];
            if (slot.state.load(.acquire) != abi.subscriber_free) continue;
            const generation = epoch.next(slot.generation.load(.monotonic)) catch {
                epoch.exhaust(self.header);
                return error.GenerationExhausted;
            };
            if (slot.state.cmpxchgWeak(abi.subscriber_free, claiming, .acq_rel, .acquire) != null) {
                continue;
            }
            slot.generation.store(generation, .release);
            slot.pid = owner_pid;
            slot.owner_identity = if (self.arena.recoverable) self.segment.process_identity else 0;
            slot.overflow = @intFromEnum(self.subscriber_overflow);
            slot.last_seen_ns.store(platform.epochNanos(), .release);
            slot.ring_head.store(0, .monotonic);
            slot.ring_tail.store(0, .monotonic);
            // Guard the replay against the reaper: the slot is not active
            // yet, but it is no longer a free slot either.
            slot.inflight.store(0, .monotonic);
            slot.consumer_inflight.store(0, .monotonic);
            const borrower = if (self.arena.recoverable)
                borrower_mod.Borrower.create(self.allocator, self, index, generation) catch |err| {
                    slot.pid = 0;
                    slot.state.store(abi.subscriber_free, .release);
                    return err;
                }
            else
                null;
            _ = slot.inflight.fetchAdd(1, .acq_rel);
            Ring.resetSlots(self.segment.ringSlotsAt(index), self.header.ring_capacity);

            var endpoint = Subscriber{
                .topic = self,
                .ring = self.ringForSlot(index),
                .slot_index = index,
                .slot_generation = generation,
                .fanout = true,
                .borrower = borrower,
            };
            replayHistory(self, &endpoint) catch {};
            // Only now can the publisher start pushing live samples: the
            // replay had a single producer (this subscriber). The epoch
            // increment after the state store makes the publisher refresh
            // its snapshot on the next publish.
            slot.state.store(abi.subscriber_active, .release);
            _ = slot.inflight.fetchSub(1, .release);
            _ = self.header.subscriber_count.fetchAdd(1, .acq_rel);
            _ = self.header.membership_epoch.fetchAdd(1, .acq_rel);
            return endpoint;
        }
        _ = self.reapDeadSubscribers();
    }
    return error.TooManySubscribers;
}

/// Replay the last `history_depth` samples into a claiming subscriber's
/// ring. Called before the slot becomes active, so the ring has one
/// producer.
fn replayHistory(self: *Topic, endpoint: *Subscriber) Error!void {
    const depth = self.header.history_depth;
    if (depth == 0) return;
    if (self.arena.recoverable) self.lockRetention();
    defer if (self.arena.recoverable) self.unlockRetention();
    const entries = self.segment.historyEntries();
    const count = @min(self.header.history_count.load(.acquire), depth);
    if (count == 0) return;
    const head = self.header.history_head.load(.acquire);
    const start = head -% count;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const handle = entries[(start +% i) & (depth - 1)];
        if (handle.isZero()) continue;
        if (self.arena.recoverable) {
            const block = self.arena.validate(handle) catch continue;
            Arena.references(block).reserveQueues(@as(u16, 1) << @as(u4, @intCast(endpoint.slot_index))) catch continue;
        } else self.arena.retain(handle) catch continue;
        endpoint.ring.tryPush(&.{
            .handle = handle,
            .kind = .data,
            .flags = 0,
            .timestamp_ns = 0,
        }) catch {
            if (self.arena.recoverable) fanout_ownership.releaseQueue(self, endpoint.slot_index, handle) else self.arena.release(handle) catch {};
        };
    }
}

pub fn lockRetention(self: *Topic) void {
    if (!self.arena.recoverable) {
        while (self.header.latch_lock.cmpxchgWeak(0, 1, .acq_rel, .acquire) != null) std.atomic.spinLoopHint();
        return;
    }
    const token = (operation.register(&self.segment) catch unreachable) + 1;
    while (self.header.latch_lock.cmpxchgWeak(0, token, .acq_rel, .acquire) != null) {
        const owner = self.header.latch_lock.load(.acquire);
        if (owner != 0 and !operation.ownerAlive(&self.segment, owner)) {
            var maintenance_guard = operation.pauseAndMaintain(&self.segment) catch unreachable;
            operation.recoverRetentionOwner(&self.segment);
            maintenance_guard.deinit();
        }
        std.atomic.spinLoopHint();
    }
}

pub fn unlockRetention(self: *Topic) void {
    self.header.latch_lock.store(0, .release);
}

pub fn detachRecoverableSubscriber(self: *Topic, index: u32, generation: u32) void {
    var maintenance_guard = operation.maintenance(&self.segment) catch return;
    defer maintenance_guard.deinit();
    const slot = &self.segment.subscriberSlots()[index];
    if (slot.generation.load(.acquire) != generation) return;
    if (slot.state.cmpxchgStrong(abi.subscriber_active, abi.subscriber_detaching, .acq_rel, .acquire) != null) return;
    _ = self.header.subscriber_count.fetchSub(1, .acq_rel);
    _ = self.header.membership_epoch.fetchAdd(1, .acq_rel);
    while (slot.inflight.load(.acquire) != 0 or slot.consumer_inflight.load(.acquire) != 0) std.atomic.spinLoopHint();
    var ring = self.ringForSlot(index);
    while (ring.tryPop()) |entry| {
        if (entry.kind != .inline_payload) fanout_ownership.releaseQueue(self, index, entry.handle);
    }
    slot.state.store(abi.subscriber_retired, .release);
    self.completeSubscriberDetach(index, generation);
}

pub fn completeSubscriberDetach(self: *Topic, index: u32, generation: u32) void {
    const slot = &self.segment.subscriberSlots()[index];
    if (slot.generation.load(.acquire) != generation or slot.state.load(.acquire) != abi.subscriber_retired) return;
    if (fanout_ownership.hasHeld(self, index)) return;
    if (slot.state.cmpxchgStrong(abi.subscriber_retired, abi.subscriber_finalizing, .acq_rel, .acquire) != null) return;
    const next = epoch.next(generation) catch {
        epoch.retireSlot(self.header, slot);
        return;
    };
    slot.generation.store(next, .release);
    slot.pid = 0;
    slot.state.store(abi.subscriber_free, .release);
    _ = self.header.membership_epoch.fetchAdd(1, .acq_rel);
}

/// Reclaim subscriber slots whose owner process died, or a claiming slot
/// that never became active. A live active subscriber is never reclaimed
/// just because it has been idle; only process death or an explicit
/// `deinit` releases it.
pub fn reapDeadSubscribers(self: *Topic) usize {
    if (!self.fanout) return 0;
    if (self.arena.recoverable) {
        var maintenance_guard = operation.maintenance(&self.segment) catch return 0;
        defer maintenance_guard.deinit();
        return operation.recoverQuiescent(&self.segment);
    }
    const slots = self.segment.subscriberSlots();
    const ttl_ns: u64 = 30 * std.time.ns_per_s;
    const now = platform.epochNanos();
    var reaped: usize = 0;
    var index: u32 = 0;
    while (index < self.max_subscribers) : (index += 1) {
        const slot = &slots[index];
        if (epoch.retiredSlot(slot)) continue;
        const raw_state = slot.state.load(.acquire);
        const state = if (self.arena.recoverable) abi.subscriberState(raw_state) else raw_state;
        if (state != abi.subscriber_active and state != abi.subscriber_claiming and
            state != abi.subscriber_retired and state != abi.subscriber_detaching and state != abi.subscriber_finalizing) continue;
        const embedded_pid = if (state == abi.subscriber_claiming and self.arena.recoverable) raw_state >> 3 else 0;
        const pid = if (embedded_pid != 0) embedded_pid else slot.pid;
        const alive = pid != 0 and platform.processAlive(pid);
        const last = slot.last_seen_ns.load(.acquire);
        const expired = last != 0 and now > last and now - last > ttl_ns;
        const dead = pid != 0 and !alive;
        // A publisher may be between its state check and its ring write.
        // Do not race it; retry on the next sweep. The exception is a
        // claiming slot whose process died during replay: that in-flight
        // count can never be released by the dead process.
        const inflight = slot.inflight.load(.acquire);
        if (inflight != 0 and !(state == abi.subscriber_claiming and dead)) continue;
        const should_reap = dead or
            (state == abi.subscriber_claiming and expired) or
            (pid == 0 and expired);
        if (!should_reap) continue;
        if (slot.state.cmpxchgWeak(raw_state, abi.subscriber_detaching, .acq_rel, .acquire) != null) {
            continue;
        }
        // Publishers that observed the old state before the CAS finish
        // their ring write before dropping their in-flight reference. A
        // dead claimant's count is cleared because it cannot finish.
        if (inflight != 0) {
            slot.inflight.store(0, .release);
        } else {
            while (slot.inflight.load(.acquire) != 0) std.atomic.spinLoopHint();
        }
        if (self.arena.recoverable) {
            // This count belongs exclusively to the dead subscriber.
            slot.consumer_inflight.store(0, .release);
            fanout_ownership.reap(self, index);
            Ring.resetSlots(self.segment.ringSlotsAt(index), self.header.ring_capacity);
            slot.ring_head.store(0, .release);
            slot.ring_tail.store(0, .release);
        } else {
            var ring = self.ringForSlot(index);
            while (ring.tryPop()) |entry| {
                if (entry.kind != .inline_payload) self.arena.release(entry.handle) catch {};
            }
        }
        const next = epoch.next(slot.generation.load(.monotonic)) catch {
            epoch.retireSlot(self.header, slot);
            if (state == abi.subscriber_active) _ = self.header.subscriber_count.fetchSub(1, .acq_rel);
            reaped += 1;
            continue;
        };
        slot.generation.store(next, .release);
        slot.pid = 0;
        slot.state.store(abi.subscriber_free, .release);
        if (state == abi.subscriber_active) _ = self.header.subscriber_count.fetchSub(1, .acq_rel);
        _ = self.header.membership_epoch.fetchAdd(1, .acq_rel);
        reaped += 1;
    }
    return reaped;
}
