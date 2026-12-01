//! Simplified DDS WaitSet / ReadCondition / GuardCondition / StatusCondition.
//!
//! ReadCondition triggers when the associated reader queue is non-empty.
//! StatusCondition triggers when an enabled DDS status changed and has not
//! been read yet. GuardCondition keeps an explicit trigger value until it is
//! reset. The WaitSet blocks on the entities' eventfds and returns the
//! conditions that are currently triggered.

const std = @import("std");
const types = @import("../rtps/types.zig");
const transport = @import("../transport/socket.zig");
const participant_mod = @import("participant.zig");
const status = @import("status.zig");

pub const Error = error{ OutOfMemory, PollFailed };

pub const SampleStateMask = struct {
    pub const read: u8 = 0x01;
    pub const not_read: u8 = 0x02;
    pub const any: u8 = 0x03;
};

pub const ViewStateMask = struct {
    pub const new: u8 = 0x01;
    pub const not_new: u8 = 0x02;
    pub const any: u8 = 0x03;
};

pub const InstanceStateMask = struct {
    pub const alive: u8 = 0x01;
    pub const disposed: u8 = 0x02;
    pub const not_alive_no_writers: u8 = 0x04;
    pub const any: u8 = 0x07;
};

pub const ReadCondition = struct {
    reader: *participant_mod.LocalReader,
    sample_states: u8 = SampleStateMask.any,
    view_states: u8 = ViewStateMask.any,
    instance_states: u8 = InstanceStateMask.any,

    pub fn init(reader: *participant_mod.LocalReader) ReadCondition {
        return .{ .reader = reader };
    }

    pub fn initWithMasks(
        reader: *participant_mod.LocalReader,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
    ) ReadCondition {
        return .{
            .reader = reader,
            .sample_states = sample_states,
            .view_states = view_states,
            .instance_states = instance_states,
        };
    }

    pub fn triggerValue(self: *const ReadCondition) bool {
        return self.reader.hasMatchingSample(self.sample_states, self.view_states, self.instance_states);
    }

    /// DDS `get_sample_state_mask`.
    pub fn getSampleStateMask(self: *const ReadCondition) u8 {
        return self.sample_states;
    }

    /// DDS `get_view_state_mask`.
    pub fn getViewStateMask(self: *const ReadCondition) u8 {
        return self.view_states;
    }

    /// DDS `get_instance_state_mask`.
    pub fn getInstanceStateMask(self: *const ReadCondition) u8 {
        return self.instance_states;
    }

    pub fn fd(self: *const ReadCondition) i32 {
        return self.reader.data_fd;
    }
};

pub const StatusCondition = struct {
    entity: union(enum) {
        reader: *participant_mod.LocalReader,
        writer: *participant_mod.LocalWriter,
        topic: *participant_mod.Topic,
    },
    enabled: std.atomic.Value(u32) = std.atomic.Value(u32).init(status.all_mask),

    pub fn initReader(reader: *participant_mod.LocalReader) StatusCondition {
        return .{ .entity = .{ .reader = reader } };
    }

    pub fn initWriter(writer: *participant_mod.LocalWriter) StatusCondition {
        return .{ .entity = .{ .writer = writer } };
    }

    pub fn initTopic(topic: *participant_mod.Topic) StatusCondition {
        return .{ .entity = .{ .topic = topic } };
    }

    /// Select which statuses can trigger this condition.
    pub fn setEnabledStatuses(self: *StatusCondition, mask: u32) void {
        self.enabled.store(mask, .release);
    }

    pub fn enabledStatuses(self: *const StatusCondition) u32 {
        return self.enabled.load(.acquire);
    }

    pub fn triggerValue(self: *const StatusCondition) bool {
        const mask = self.enabled.load(.acquire);
        switch (self.entity) {
            .reader => |reader| {
                reader.participant.mutex.lock();
                defer reader.participant.mutex.unlock();
                return (reader.status_pending & mask) != 0;
            },
            .writer => |writer| {
                writer.participant.mutex.lock();
                defer writer.participant.mutex.unlock();
                return (writer.status_pending & mask) != 0;
            },
            .topic => |topic| {
                topic.participant.mutex.lock();
                defer topic.participant.mutex.unlock();
                return (topic.status_pending & mask) != 0;
            },
        }
    }

    pub fn fd(self: *const StatusCondition) i32 {
        return switch (self.entity) {
            .reader => |reader| reader.data_fd,
            .writer => |writer| writer.status_fd,
            .topic => |topic| topic.status_fd,
        };
    }
};

pub const GuardCondition = struct {
    fd: i32,

    pub fn init() !GuardCondition {
        const rc = std.os.linux.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.PollFailed;
        return .{ .fd = @intCast(rc) };
    }

    pub fn deinit(self: *GuardCondition) void {
        if (self.fd >= 0) _ = std.os.linux.close(self.fd);
        self.fd = -1;
    }

    pub fn setTriggerValue(self: *GuardCondition, value: bool) void {
        if (self.fd < 0) return;
        if (value) {
            const one: u64 = 1;
            _ = std.os.linux.write(self.fd, std.mem.asBytes(&one), @sizeOf(u64));
        } else {
            var counter: u64 = 0;
            _ = std.posix.read(self.fd, std.mem.asBytes(&counter)) catch {};
        }
    }

    pub fn triggerValue(self: *const GuardCondition) bool {
        if (self.fd < 0) return false;
        var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 0) catch return false;
        return ready > 0;
    }
};

pub const QueryPredicate = *const fn (context: ?*anyopaque, payload: []const u8) bool;

/// A ReadCondition that additionally evaluates a content-filter expression
/// against queued samples. The predicate runs under the participant mutex and
/// must not call back into the participant.
pub const QueryCondition = struct {
    reader: *participant_mod.LocalReader,
    context: ?*anyopaque = null,
    predicate: QueryPredicate,
    sample_states: u8 = SampleStateMask.any,
    view_states: u8 = ViewStateMask.any,
    instance_states: u8 = InstanceStateMask.any,

    pub fn triggerValue(self: *const QueryCondition) bool {
        return self.reader.hasMatchingQuery(
            self.sample_states,
            self.view_states,
            self.instance_states,
            self.context,
            self.predicate,
        );
    }

    /// DDS `get_sample_state_mask`.
    pub fn getSampleStateMask(self: *const QueryCondition) u8 {
        return self.sample_states;
    }

    /// DDS `get_view_state_mask`.
    pub fn getViewStateMask(self: *const QueryCondition) u8 {
        return self.view_states;
    }

    /// DDS `get_instance_state_mask`.
    pub fn getInstanceStateMask(self: *const QueryCondition) u8 {
        return self.instance_states;
    }

    pub fn fd(self: *const QueryCondition) i32 {
        return self.reader.data_fd;
    }
};

pub const Condition = union(enum) {
    reader: *ReadCondition,
    status: *StatusCondition,
    query: *QueryCondition,
    guard: *GuardCondition,
};

pub const WaitSet = struct {
    gpa: std.mem.Allocator,
    conditions: std.ArrayListUnmanaged(Condition) = .empty,
    triggered: std.ArrayListUnmanaged(Condition) = .empty,

    pub fn init(gpa: std.mem.Allocator) WaitSet {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *WaitSet) void {
        for (self.conditions.items) |condition| unregisterWaiter(condition);
        self.conditions.deinit(self.gpa);
        self.triggered.deinit(self.gpa);
    }

    /// DDS `get_conditions`: copy the currently attached conditions.
    pub fn getConditions(self: *WaitSet, gpa: std.mem.Allocator) ![]Condition {
        return gpa.dupe(Condition, self.conditions.items);
    }

    pub fn add(self: *WaitSet, condition: Condition) Error!void {
        try self.conditions.append(self.gpa, condition);
        // Register as a waiter so the entity signals its eventfd when the
        // condition can become true; otherwise the poll below would never
        // wake up.
        switch (condition) {
            .reader => |rc| {
                rc.reader.participant.mutex.lock();
                rc.reader.waiters += 1;
                rc.reader.participant.mutex.unlock();
            },
            .status => |sc| registerWaiter(sc, 1),
            .query => |qc| {
                qc.reader.participant.mutex.lock();
                qc.reader.waiters += 1;
                qc.reader.participant.mutex.unlock();
            },
            .guard => {},
        }
    }

    /// DDS `detach_condition`: remove a condition previously added with
    /// `add` and drop its waiter registration.
    pub fn remove(self: *WaitSet, condition: Condition) void {
        for (self.conditions.items, 0..) |existing, i| {
            if (!sameCondition(existing, condition)) continue;
            _ = self.conditions.orderedRemove(i);
            unregisterWaiter(condition);
            return;
        }
    }

    fn sameCondition(a: Condition, b: Condition) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .reader => |p| p == b.reader,
            .status => |p| p == b.status,
            .query => |p| p == b.query,
            .guard => |p| p == b.guard,
        };
    }

    fn unregisterWaiter(condition: Condition) void {
        switch (condition) {
            .reader => |rc| {
                rc.reader.participant.mutex.lock();
                if (rc.reader.waiters > 0) rc.reader.waiters -= 1;
                rc.reader.participant.mutex.unlock();
            },
            .status => |sc| registerWaiter(sc, -1),
            .query => |qc| {
                qc.reader.participant.mutex.lock();
                if (qc.reader.waiters > 0) qc.reader.waiters -= 1;
                qc.reader.participant.mutex.unlock();
            },
            .guard => {},
        }
    }

    fn registerWaiter(condition: *StatusCondition, delta: isize) void {
        switch (condition.entity) {
            .reader => |reader| {
                reader.participant.mutex.lock();
                if (delta > 0) {
                    reader.waiters += 1;
                } else if (reader.waiters > 0) {
                    reader.waiters -= 1;
                }
                reader.participant.mutex.unlock();
            },
            .writer => |writer| {
                writer.participant.mutex.lock();
                if (delta > 0) {
                    writer.status_waiters += 1;
                } else if (writer.status_waiters > 0) {
                    writer.status_waiters -= 1;
                }
                writer.participant.mutex.unlock();
            },
            .topic => |topic| {
                topic.participant.mutex.lock();
                if (delta > 0) {
                    topic.status_waiters += 1;
                } else if (topic.status_waiters > 0) {
                    topic.status_waiters -= 1;
                }
                topic.participant.mutex.unlock();
            },
        }
    }

    fn isTriggered(condition: Condition) bool {
        return switch (condition) {
            .reader => |rc| rc.triggerValue(),
            .status => |sc| sc.triggerValue(),
            .query => |qc| qc.triggerValue(),
            .guard => |gc| gc.triggerValue(),
        };
    }

    fn fdOf(condition: Condition) i32 {
        return switch (condition) {
            .reader => |rc| rc.fd(),
            .status => |sc| sc.fd(),
            .query => |qc| qc.fd(),
            .guard => |gc| gc.fd,
        };
    }

    fn drainReader(condition: Condition) void {
        const fd = fdOf(condition);
        if (fd < 0) return;
        var counter: u64 = 0;
        _ = std.posix.read(fd, std.mem.asBytes(&counter)) catch {};
    }

    /// Wait for one or more conditions. The returned slice is owned by the
    /// WaitSet and remains valid until the next call.
    pub fn wait(self: *WaitSet, timeout_ms: i32) Error![]Condition {
        const infinite = timeout_ms < 0;
        const deadline = types.monotonicNanos() + @as(i64, timeout_ms) * std.time.ns_per_ms;

        while (true) {
            self.triggered.clearRetainingCapacity();
            for (self.conditions.items) |condition| {
                if (isTriggered(condition)) try self.triggered.append(self.gpa, condition);
            }
            if (self.triggered.items.len > 0) return self.triggered.items;
            if (!infinite and types.monotonicNanos() >= deadline) return self.triggered.items;

            var fds: std.ArrayListUnmanaged(std.posix.pollfd) = .empty;
            defer fds.deinit(self.gpa);
            var index: std.ArrayListUnmanaged(usize) = .empty;
            defer index.deinit(self.gpa);
            for (self.conditions.items, 0..) |condition, i| {
                const fd = fdOf(condition);
                if (fd < 0) continue;
                try fds.append(self.gpa, .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 });
                try index.append(self.gpa, i);
            }
            if (fds.items.len == 0) {
                transport.sleepMs(1);
                continue;
            }

            const remaining: i32 = if (infinite)
                -1
            else
                @intCast(@max(0, @divTrunc(deadline - types.monotonicNanos(), std.time.ns_per_ms)));
            const ready = std.posix.poll(fds.items, remaining) catch return error.PollFailed;
            if (ready == 0) return self.triggered.items;
            for (fds.items, index.items) |poll_fd, condition_index| {
                if ((poll_fd.revents & std.posix.POLL.IN) != 0) {
                    drainReader(self.conditions.items[condition_index]);
                }
            }
        }
    }
};

test "guard condition trigger value" {
    var guard = try GuardCondition.init();
    defer guard.deinit();
    try std.testing.expect(!guard.triggerValue());
    guard.setTriggerValue(true);
    try std.testing.expect(guard.triggerValue());
    guard.setTriggerValue(false);
    try std.testing.expect(!guard.triggerValue());
}

test "detach removes a condition from the wait set" {
    var wait_set = WaitSet.init(std.testing.allocator);
    defer wait_set.deinit();
    var guard = try GuardCondition.init();
    defer guard.deinit();
    try wait_set.add(.{ .guard = &guard });
    const conditions = try wait_set.getConditions(std.testing.allocator);
    defer std.testing.allocator.free(conditions);
    try std.testing.expectEqual(@as(usize, 1), conditions.len);
    guard.setTriggerValue(true);
    try std.testing.expectEqual(@as(usize, 1), (try wait_set.wait(0)).len);
    wait_set.remove(.{ .guard = &guard });
    try std.testing.expectEqual(@as(usize, 0), (try wait_set.wait(0)).len);
    // Removing an unknown condition is a no-op.
    wait_set.remove(.{ .guard = &guard });
}
