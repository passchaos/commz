//! Process-local views sharing generation-checked canonical subscriber bits.
const std = @import("std");
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");
const Topic = @import("topic.zig").Topic;
const Arena = @import("allocator.zig").Arena;
const operation = @import("operation.zig");
pub const Error = error{ OutOfMemory, InvalidState, StaleHandle } || operation.Error;

pub const Borrower = struct {
    allocator: std.mem.Allocator,
    topic: *Topic,
    slot_index: u32,
    slot_generation: u32,
    pid: u32,
    tokens: []Token,
    /// One endpoint plus one for each token with local views.
    references: std.atomic.Value(usize) = .init(1),
    endpoint_live: bool = true,

    pub fn create(allocator: std.mem.Allocator, topic: *Topic, index: u32, generation: u32) Error!*Borrower {
        const self = allocator.create(Borrower) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);
        const tokens = allocator.alloc(Token, @intCast(topic.header.block_count)) catch return error.OutOfMemory;
        self.* = .{
            .allocator = allocator,
            .topic = topic,
            .slot_index = index,
            .slot_generation = generation,
            .pid = platform.pid(),
            .tokens = tokens,
        };
        for (tokens) |*token| token.* = .{ .borrower = self };
        _ = topic.borrower_count.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn slot(self: *Borrower) *abi.SubscriberSlot {
        return &self.topic.segment.subscriberSlots()[self.slot_index];
    }

    /// Consumer progress has its own counter: unlike publishers, a dead
    /// consumer's unfinished count belongs to exactly this slot's PID.
    pub fn beginTake(self: *Borrower) Error!void {
        if (self.pid != platform.pid()) return error.InvalidState;
        const shared = self.slot();
        _ = shared.consumer_inflight.fetchAdd(1, .acq_rel);
        if (shared.generation.load(.acquire) != self.slot_generation or
            shared.state.load(.acquire) != abi.subscriber_active)
        {
            _ = shared.consumer_inflight.fetchSub(1, .release);
            return error.InvalidState;
        }
    }

    pub fn endTake(self: *Borrower) void {
        _ = self.slot().consumer_inflight.fetchSub(1, .release);
    }

    /// The caller has validated the handle and, for queue takes, holds a
    /// consumer progress guard. No allocation occurs after subscribe.
    pub fn acquire(self: *Borrower, handle: abi.MessageHandle, block: *abi.BlockHeader, from_queue: bool) Error!*Token {
        var operation_guard = try operation.enter(&self.topic.segment);
        defer operation_guard.deinit();
        const checked = self.topic.arena.validate(handle) catch |err| switch (err) {
            error.StaleHandle => return error.StaleHandle,
            else => return error.InvalidState,
        };
        if (checked != block) return error.InvalidState;
        const index = (handle.offset - self.topic.arena.data_offset) / self.topic.arena.block_size;
        if (index >= self.tokens.len) return error.InvalidState;
        const token = &self.tokens[@intCast(index)];
        token.lock();
        defer token.mutex.unlock();
        if (self.slot().generation.load(.acquire) != self.slot_generation or
            @as(u32, @truncate(block.generation.load(.acquire))) != handle.generation) return error.StaleHandle;
        if (token.local_references > 0 and token.handle.generation != handle.generation) return error.StaleHandle;
        const refs = Arena.references(block);
        if (from_queue) {
            refs.transferToOwner(self.slot_index) catch return error.InvalidState;
        } else {
            _ = refs.retainOwner(self.slot_index) catch return error.InvalidState;
        }
        if (token.local_references == 0) {
            token.handle = handle;
            token.block = block;
            _ = self.references.fetchAdd(1, .monotonic);
        }
        token.local_references += 1;
        return token;
    }

    pub fn close(self: *Borrower) void {
        if (!self.endpoint_live) return;
        self.endpoint_live = false;
        self.topic.detachRecoverableSubscriber(self.slot_index, self.slot_generation);
        self.dropReference();
    }

    fn dropReference(self: *Borrower) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        _ = self.topic.borrower_count.fetchSub(1, .release);
        const allocator = self.allocator;
        allocator.free(self.tokens);
        allocator.destroy(self);
    }
};

pub const Token = struct {
    borrower: *Borrower,
    mutex: std.atomic.Mutex = .unlocked,
    local_references: usize = 0,
    handle: abi.MessageHandle = .{},
    block: *abi.BlockHeader = undefined,

    fn lock(self: *Token) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn retain(self: *Token, handle: abi.MessageHandle) Error!void {
        self.lock();
        defer self.mutex.unlock();
        if (self.local_references == 0 or self.handle.generation != handle.generation or
            self.borrower.slot().generation.load(.acquire) != self.borrower.slot_generation or
            @as(u32, @truncate(self.block.generation.load(.acquire))) != handle.generation) return error.StaleHandle;
        self.local_references += 1;
    }

    pub fn release(self: *Token, handle: abi.MessageHandle) void {
        var operation_guard = operation.enter(&self.borrower.topic.segment) catch unreachable;
        defer operation_guard.deinit();
        self.lock();
        if (self.local_references == 0 or self.handle.generation != handle.generation or self.handle.offset != handle.offset) {
            self.mutex.unlock();
            return;
        }
        self.local_references -= 1;
        if (self.local_references != 0) {
            self.mutex.unlock();
            return;
        }
        const borrower = self.borrower;
        const topic = borrower.topic;
        if (borrower.slot().generation.load(.acquire) == borrower.slot_generation and
            @as(u32, @truncate(self.block.generation.load(.acquire))) == self.handle.generation)
        {
            const freed = Arena.references(self.block).releaseOwner(borrower.slot_index) catch false;
            if (freed) topic.arena.recycleBlock(self.block, self.handle) catch {};
        }
        // The local last-release and a new acquisition are serialized until
        // the shared canonical bit has been cleared.
        self.mutex.unlock();
        topic.completeSubscriberDetach(borrower.slot_index, borrower.slot_generation);
        borrower.dropReference();
    }
};
