//! DDS Topic entities and topic-level QoS.
//!
//! Topics own their name/type and the TopicQos policies. Writers and readers
//! created on a topic keep a reference while they exist; `deleteTopic` fails
//! until they are destroyed. `copyToWriterQos`/`copyToReaderQos` implement the
//! DDS `copy_from_topic_qos` helper.

const std = @import("std");
const types = @import("../rtps/types.zig");
const qos = @import("qos.zig");
const status = @import("status.zig");
const waitset = @import("waitset.zig");
const participant_mod = @import("participant.zig");

pub const TopicQos = struct {
    durability: qos.Durability = .{},
    durability_service: qos.DurabilityService = .{},
    deadline: types.Duration = types.Duration.infinite,
    latency_budget: types.Duration = .{},
    lifespan: types.Duration = types.Duration.infinite,
    ownership: qos.OwnershipKind = .shared,
    destination_order: qos.DestinationOrderKind = .reception,
    history: qos.History = .{},
    resource_limits: qos.ResourceLimits = .{},
    reliability: qos.Reliability = .{},
    transport_priority: i32 = 0,
    topic_data: []const u8 = "",
};

pub const TopicListener = struct {
    context: ?*anyopaque = null,
    on_inconsistent_topic: ?*const fn (context: ?*anyopaque, topic: *Topic, st: status.InconsistentTopicStatus) void = null,
};

pub const Topic = struct {
    participant: *participant_mod.Participant,
    name: []u8,
    type_name: []u8,
    /// DDS instance handle.
    handle: [16]u8 = [_]u8{0} ** 16,
    qos: TopicQos = .{},
    /// Owned copy backing `qos.topic_data`.
    topic_data_owned: []u8 = &.{},
    /// Number of live writers/readers created on this topic.
    users: usize = 0,
    /// Number of `createTopic` calls that have not been matched by
    /// `deleteTopic`.
    refs: usize = 1,
    /// Remote endpoints with this topic name but a different type.
    inconsistent_count: u64 = 0,
    inconsistent_last_read: u64 = 0,
    /// StatusCondition state for INCONSISTENT_TOPIC.
    status_pending: u32 = 0,
    status_mask: u32 = status.bit(.inconsistent_topic),
    status_fd: i32 = -1,
    status_waiters: usize = 0,
    /// DDS TopicListener. Borrowed; the caller keeps it alive.
    listener: ?*const TopicListener = null,

    /// DDS `get_statuscondition` for the topic.
    pub fn statusCondition(self: *Topic) waitset.StatusCondition {
        return waitset.StatusCondition.initTopic(self);
    }

    pub fn setStatusMask(self: *Topic, mask: u32) void {
        const mutex = self.lock();
        self.status_mask = mask;
        const changed = status.bit(.inconsistent_topic);
        var wake = false;
        if ((mask & changed) != 0 and self.inconsistent_count > self.inconsistent_last_read) {
            self.status_pending |= changed;
            wake = self.status_fd >= 0 and self.status_waiters > 0;
        } else {
            self.status_pending &= ~changed;
        }
        mutex.unlock();
        if (wake) {
            const one: u64 = 1;
            _ = std.os.linux.write(self.status_fd, std.mem.asBytes(&one), @sizeOf(u64));
        }
    }

    pub fn statusMask(self: *const Topic) u32 {
        const mutex = self.lock();
        defer mutex.unlock();
        return self.status_mask;
    }

    pub fn statusChanges(self: *const Topic) u32 {
        const mutex = self.lock();
        defer mutex.unlock();
        return self.status_pending;
    }

    fn lock(self: *const Topic) *participant_mod.SpinLock {
        const mutex: *participant_mod.SpinLock = @constCast(&self.participant.mutex);
        mutex.lock();
        return mutex;
    }

    /// DDS `get_inconsistent_topic_status` without clearing the change count.
    pub fn getInconsistentTopicStatus(self: *const Topic) status.InconsistentTopicStatus {
        const mutex = self.lock();
        defer mutex.unlock();
        return .{
            .total_count = self.inconsistent_count,
            .total_count_change = self.inconsistent_count - self.inconsistent_last_read,
        };
    }

    /// DDS `get_inconsistent_topic_status`, resetting the change count.
    pub fn readInconsistentTopicStatus(self: *Topic) status.InconsistentTopicStatus {
        const mutex = self.lock();
        defer mutex.unlock();
        const out = status.InconsistentTopicStatus{
            .total_count = self.inconsistent_count,
            .total_count_change = self.inconsistent_count - self.inconsistent_last_read,
        };
        self.inconsistent_last_read = self.inconsistent_count;
        self.status_pending &= ~status.bit(.inconsistent_topic);
        return out;
    }

    pub fn getName(self: *const Topic) []const u8 {
        return self.name;
    }

    /// DDS `set_listener`. The listener is borrowed and may be cleared.
    pub fn setListener(self: *Topic, listener: ?*const TopicListener) void {
        const mutex = self.lock();
        self.listener = listener;
        mutex.unlock();
    }

    pub fn getListener(self: *const Topic) ?*const TopicListener {
        const mutex = self.lock();
        defer mutex.unlock();
        return self.listener;
    }

    pub fn getTypeName(self: *const Topic) []const u8 {
        return self.type_name;
    }

    pub fn getQos(self: *const Topic) TopicQos {
        return self.qos;
    }

    /// DDS `set_qos`. Only TOPIC_DATA is mutable for a Topic; changing any
    /// other policy returns `error.ImmutablePolicy`.
    pub fn setQos(self: *Topic, new_qos: TopicQos) !void {
        const mutex = self.lock();
        defer mutex.unlock();
        var old_immutable = self.qos;
        old_immutable.topic_data = "";
        var new_immutable = new_qos;
        new_immutable.topic_data = "";
        if (!std.meta.eql(old_immutable, new_immutable)) return error.ImmutablePolicy;
        if (std.mem.eql(u8, self.qos.topic_data, new_qos.topic_data)) return;
        const copy = try self.participant.gpa.dupe(u8, new_qos.topic_data);
        if (self.topic_data_owned.len != 0) self.participant.gpa.free(self.topic_data_owned);
        self.topic_data_owned = copy;
        self.qos.topic_data = copy;
    }

    pub fn getParticipant(self: *const Topic) *participant_mod.Participant {
        return self.participant;
    }

    pub fn deinit(self: *Topic, gpa: std.mem.Allocator) void {
        if (self.status_fd >= 0) _ = std.os.linux.close(self.status_fd);
        if (self.topic_data_owned.len != 0) gpa.free(self.topic_data_owned);
        gpa.free(self.name);
        gpa.free(self.type_name);
        gpa.destroy(self);
    }
};

/// DDS `copy_from_topic_qos` for a DataWriter.
pub fn copyToWriterQos(writer: *qos.WriterQos, topic_qos: TopicQos) void {
    writer.durability = topic_qos.durability;
    writer.durability_service = topic_qos.durability_service;
    writer.deadline = topic_qos.deadline;
    writer.latency_budget = topic_qos.latency_budget;
    writer.lifespan = topic_qos.lifespan;
    writer.ownership = topic_qos.ownership;
    writer.destination_order = topic_qos.destination_order;
    writer.history = topic_qos.history;
    writer.resource_limits = topic_qos.resource_limits;
    writer.reliability = topic_qos.reliability;
    writer.transport_priority = topic_qos.transport_priority;
    writer.topic_data = topic_qos.topic_data;
}

/// DDS `copy_from_topic_qos` for a DataReader.
pub fn copyToReaderQos(reader: *qos.ReaderQos, topic_qos: TopicQos) void {
    reader.durability = topic_qos.durability;
    reader.durability_service = topic_qos.durability_service;
    reader.deadline = topic_qos.deadline;
    reader.latency_budget = topic_qos.latency_budget;
    reader.ownership = topic_qos.ownership;
    reader.destination_order = topic_qos.destination_order;
    reader.history = topic_qos.history;
    reader.resource_limits = topic_qos.resource_limits;
    reader.reliability = topic_qos.reliability;
    reader.topic_data = topic_qos.topic_data;
}
