//! DDS Publisher and Subscriber entities.
//!
//! Publishers and subscribers own their writers/readers, apply the
//! partition/presentation QoS to endpoints created through them, and expose
//! the DDS lookup/delete-contained operations. EntityFactory
//! `autoenable_created_entities` on the Publisher/Subscriber controls whether
//! newly created endpoints start enabled.

const std = @import("std");
const qos = @import("qos.zig");
const types = @import("../rtps/types.zig");
const status = @import("status.zig");
const sample_mod = @import("sample.zig");
const coherent = @import("coherent.zig");
const topic_mod = @import("topic.zig");
const participant_mod = @import("participant.zig");

const Participant = participant_mod.Participant;
const LocalWriter = participant_mod.LocalWriter;
const LocalReader = participant_mod.LocalReader;

pub const PublisherQos = struct {
    partition: []const u8 = "",
    presentation: qos.Presentation = .{},
    group_data: []const u8 = "",
    autoenable_created_entities: bool = true,
};

pub const SubscriberQos = struct {
    partition: []const u8 = "",
    presentation: qos.Presentation = .{},
    group_data: []const u8 = "",
    autoenable_created_entities: bool = true,
};

/// Publisher-level listener. Writer status events are delivered here when the
/// writer has no listener of its own.
pub const PublisherListener = struct {
    context: ?*anyopaque = null,
    on_publication_matched: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.MatchedStatus) void = null,
    on_offered_deadline_missed: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.DeadlineMissedStatus) void = null,
    on_liveliness_lost: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.CountStatus) void = null,
    on_offered_incompatible_qos: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.IncompatibleQosStatus) void = null,
};

/// Subscriber-level listener. `on_data_on_readers` takes precedence over
/// per-reader data callbacks, matching the DDS listener delegation rules.
pub const SubscriberListener = struct {
    context: ?*anyopaque = null,
    on_data_on_readers: ?*const fn (context: ?*anyopaque, subscriber: *Subscriber) void = null,
    on_data_available: ?*const fn (context: ?*anyopaque, reader: *LocalReader) void = null,
    on_subscription_matched: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.MatchedStatus) void = null,
    on_liveliness_changed: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.LivelinessChangedStatus) void = null,
    on_requested_deadline_missed: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.DeadlineMissedStatus) void = null,
    on_sample_rejected: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.SampleRejectedStatus) void = null,
    on_sample_lost: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.CountStatus) void = null,
    on_requested_incompatible_qos: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.IncompatibleQosStatus) void = null,
};

/// One DataWriter's contribution to a publisher group coherent set.
pub const GroupWriter = struct {
    guid: types.Guid,
    /// Sequence number of the writer's end-of-coherent-set marker.
    end_sn: i64 = 0,
    closed: bool = false,
};

/// A publisher group coherent set observed by readers of one Subscriber.
/// `topic` is owned and only set for TOPIC access scope.
pub const GroupSet = struct {
    prefix: types.GuidPrefix,
    set_id: i64,
    topic: ?[]u8 = null,
    writers: std.ArrayListUnmanaged(GroupWriter) = .empty,
    first_seen_ns: i64 = 0,

    pub fn writerState(self: *const GroupSet, guid: types.Guid) ?*const GroupWriter {
        for (self.writers.items) |*writer| {
            if (writer.guid.eql(guid)) return writer;
        }
        return null;
    }

    pub fn ready(self: *const GroupSet) bool {
        for (self.writers.items) |writer| {
            if (!writer.closed) return false;
        }
        return true;
    }
};

pub const Publisher = struct {
    participant: *Participant,
    /// DDS instance handle.
    handle: [16]u8 = [_]u8{0} ** 16,
    qos: PublisherQos = .{},
    partition_owned: []u8 = &.{},
    group_data_owned: []u8 = &.{},
    /// Default writer QoS used by `createDataWriterDefault`.
    default_writer_qos: qos.WriterQos = .{},
    default_partition_owned: []u8 = &.{},
    writers: std.ArrayListUnmanaged(*LocalWriter) = .empty,
    /// Nesting depth of `beginCoherentChanges`. The outermost begin opens a
    /// coherent set on every contained writer; the outermost end closes them.
    coherent_depth: u32 = 0,
    /// PID_GROUP_COHERENT_SET of the current outermost set; null until the
    /// first sample is written. Group sequence numbers come from the
    /// participant-wide counter, so ids are unique across publishers.
    group_set_first: ?i64 = null,
    /// Nesting depth of `suspendPublications`. Writers of a suspended
    /// publisher keep coalescing samples instead of sending them.
    suspend_depth: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Publisher-level status listener, delegated to when a writer has none.
    listener: ?PublisherListener = null,

    pub fn createDataWriter(
        self: *Publisher,
        topic_name: []const u8,
        type_name: []const u8,
        options: participant_mod.WriterOptions,
    ) !*LocalWriter {
        var effective = options;
        if (effective.qos.partition.len == 0) effective.qos.partition = self.qos.partition;
        effective.qos.presentation = self.qos.presentation;
        effective.enabled = self.qos.autoenable_created_entities;
        const writer = try self.participant.createWriter(topic_name, type_name, effective);
        self.participant.mutex.lock();
        self.writers.append(self.participant.gpa, writer) catch {
            writer.publisher_ref = null;
            self.participant.mutex.unlock();
            self.participant.destroyWriter(writer);
            return error.OutOfMemory;
        };
        writer.publisher_ref = self;
        // A writer created while the publisher's coherent set is open joins
        // that set so its first write is not visible on its own.
        const join_depth = self.coherent_depth;
        self.participant.mutex.unlock();
        var joined: u32 = 0;
        while (joined < join_depth) : (joined += 1) {
            self.participant.beginCoherentSet(writer) catch break;
        }
        return writer;
    }

    /// DDS `get_default_datawriter_qos`.
    pub fn getDefaultDataWriterQos(self: *Publisher) qos.WriterQos {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.default_writer_qos;
    }

    /// DDS `copy_from_topic_qos`: copy the topic-level policies into a
    /// writer QoS.
    pub fn copyFromTopicQos(self: *Publisher, writer_qos: *qos.WriterQos, topic_qos: topic_mod.TopicQos) void {
        _ = self;
        topic_mod.copyToWriterQos(writer_qos, topic_qos);
    }

    /// DDS `set_default_datawriter_qos`; affects subsequent
    /// `createDataWriterDefault` calls.
    pub fn setDefaultDataWriterQos(self: *Publisher, new_qos: qos.WriterQos) !void {
        const partition_copy = try self.participant.gpa.dupe(u8, new_qos.partition);
        self.participant.mutex.lock();
        if (self.default_partition_owned.len != 0) self.participant.gpa.free(self.default_partition_owned);
        self.default_partition_owned = partition_copy;
        var qos_copy = new_qos;
        qos_copy.partition = partition_copy;
        self.default_writer_qos = qos_copy;
        self.participant.mutex.unlock();
    }

    /// DDS `create_datawriter` with `DATAWRITER_QOS_DEFAULT`.
    pub fn createDataWriterDefault(
        self: *Publisher,
        topic_name: []const u8,
        type_name: []const u8,
    ) !*LocalWriter {
        return self.createDataWriter(topic_name, type_name, .{ .qos = self.getDefaultDataWriterQos() });
    }

    /// DDS `begin_coherent_changes`: open a coherent set on every DataWriter
    /// currently attached to this publisher. The operation is a no-op when
    /// the publisher's PRESENTATION QoS does not request coherent access.
    /// Nested calls are balanced by matching `endCoherentChanges` calls.
    pub fn beginCoherentChanges(self: *Publisher) !void {
        if (!self.qos.presentation.coherent_access) return;
        const participant = self.participant;
        participant.mutex.lock();
        self.coherent_depth += 1;
        const outermost = self.coherent_depth == 1;
        if (outermost) self.group_set_first = null;
        const snapshot = if (outermost) blk: {
            const copy = participant.gpa.dupe(*LocalWriter, self.writers.items) catch {
                self.coherent_depth -= 1;
                participant.mutex.unlock();
                return error.OutOfMemory;
            };
            break :blk copy;
        } else null;
        participant.mutex.unlock();
        defer if (snapshot) |writers| participant.gpa.free(writers);
        if (snapshot) |writers| {
            for (writers) |writer| {
                participant.beginCoherentSet(writer) catch |err| switch (err) {
                    error.NotEnabled, error.CoherentAccessNotEnabled => continue,
                    else => return err,
                };
            }
        }
    }

    /// DDS `end_coherent_changes`: close the innermost publisher coherent set.
    /// Only the outermost call emits the end-of-coherent-set markers.
    pub fn endCoherentChanges(self: *Publisher) !void {
        if (!self.qos.presentation.coherent_access) return;
        const participant = self.participant;
        participant.mutex.lock();
        if (self.coherent_depth == 0) {
            participant.mutex.unlock();
            return error.NoCoherentSet;
        }
        self.coherent_depth -= 1;
        const outermost = self.coherent_depth == 0;
        const snapshot = if (outermost) blk: {
            const copy = participant.gpa.dupe(*LocalWriter, self.writers.items) catch {
                self.coherent_depth += 1;
                participant.mutex.unlock();
                return error.OutOfMemory;
            };
            break :blk copy;
        } else null;
        participant.mutex.unlock();
        defer if (snapshot) |writers| participant.gpa.free(writers);
        defer if (outermost) {
            participant.mutex.lock();
            self.group_set_first = null;
            participant.mutex.unlock();
        };
        if (snapshot) |writers| {
            for (writers) |writer| {
                participant.endCoherentSet(writer) catch |err| switch (err) {
                    error.NoCoherentSet => continue,
                    else => return err,
                };
            }
        }
    }

    /// DDS `suspend_publications`: stop sending coalesced samples until the
    /// matching `resumePublications`. Suspension is a hint; the writer keeps
    /// staging samples so a burst is delivered as one batch on resume.
    pub fn suspendPublications(self: *Publisher) !void {
        _ = self.suspend_depth.fetchAdd(1, .monotonic);
    }

    /// DDS `resume_publications`: flush the publisher's writers once the
    /// outermost suspension ends.
    pub fn resumePublications(self: *Publisher) !void {
        while (true) {
            const depth = self.suspend_depth.load(.monotonic);
            if (depth == 0) return error.NoSuspendedPublications;
            if (self.suspend_depth.cmpxchgWeak(depth, depth - 1, .monotonic, .monotonic) == null) {
                if (depth == 1) self.flushSuspendedWriters();
                return;
            }
        }
    }

    fn flushSuspendedWriters(self: *Publisher) void {
        const participant = self.participant;
        participant.mutex.lock();
        const snapshot = participant.gpa.dupe(*LocalWriter, self.writers.items) catch {
            participant.mutex.unlock();
            return;
        };
        participant.mutex.unlock();
        defer participant.gpa.free(snapshot);
        for (snapshot) |writer| writer.flushPending();
    }

    /// DDS `wait_for_acknowledgments` on the publisher: wait until every
    /// contained reliable writer's samples written before the call are
    /// acknowledged, or the timeout expires.
    pub fn waitForAcknowledgments(self: *Publisher, timeout_ms: i32) !bool {
        const participant = self.participant;
        participant.mutex.lock();
        const snapshot = participant.gpa.dupe(*LocalWriter, self.writers.items) catch {
            participant.mutex.unlock();
            return error.OutOfMemory;
        };
        participant.mutex.unlock();
        defer participant.gpa.free(snapshot);

        const infinite = timeout_ms < 0;
        const deadline = if (infinite)
            std.math.maxInt(i64)
        else
            types.monotonicNanos() +| @as(i64, timeout_ms) * std.time.ns_per_ms;
        for (snapshot) |writer| {
            if (!writer.isEnabled()) continue;
            writer.flushPending();
            const remaining_ms: i32 = if (infinite)
                -1
            else blk: {
                const remaining = deadline - types.monotonicNanos();
                if (remaining <= 0) return false;
                break :blk @intCast(@max(1, @divTrunc(remaining, std.time.ns_per_ms)));
            };
            if (!try participant.waitForWriterAcks(writer, remaining_ms)) return false;
        }
        return true;
    }

    /// Update the publisher QoS. Existing writers keep the QoS they were
    /// created with; writers created afterwards inherit the new partition,
    /// presentation and group data.
    pub fn setQos(self: *Publisher, new_qos: PublisherQos) !void {
        const participant = self.participant;
        const partition = try participant.gpa.dupe(u8, new_qos.partition);
        errdefer if (partition.len != 0) participant.gpa.free(partition);
        const group_data = try participant.gpa.dupe(u8, new_qos.group_data);
        errdefer if (group_data.len != 0) participant.gpa.free(group_data);
        var qos_copy = new_qos;
        qos_copy.partition = partition;
        qos_copy.group_data = group_data;

        participant.mutex.lock();
        const old_partition = self.partition_owned;
        const old_group = self.group_data_owned;
        self.qos = qos_copy;
        self.partition_owned = partition;
        self.group_data_owned = group_data;
        participant.mutex.unlock();

        if (old_partition.len != 0) participant.gpa.free(old_partition);
        if (old_group.len != 0) participant.gpa.free(old_group);
    }

    pub fn deleteDataWriter(self: *Publisher, writer: *LocalWriter) void {
        self.participant.destroyWriter(writer);
    }

    /// DDS `get_datawriters`: copy the writers created by this publisher.
    pub fn getDataWriters(self: *Publisher, gpa: std.mem.Allocator) ![]*LocalWriter {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return gpa.dupe(*LocalWriter, self.writers.items);
    }

    pub fn lookupDataWriter(self: *Publisher, topic_name: []const u8) ?*LocalWriter {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        for (self.writers.items) |writer| {
            if (std.mem.eql(u8, writer.topic_name, topic_name)) return writer;
        }
        return null;
    }

    pub fn deleteContainedEntities(self: *Publisher) void {
        while (true) {
            self.participant.mutex.lock();
            const writer = if (self.writers.items.len > 0)
                self.writers.items[self.writers.items.len - 1]
            else
                null;
            self.participant.mutex.unlock();
            const w = writer orelse break;
            self.participant.destroyWriter(w);
        }
    }

    pub fn getQos(self: *const Publisher) PublisherQos {
        return self.qos;
    }

    pub fn getListener(self: *const Publisher) ?PublisherListener {
        const participant = self.participant;
        participant.mutex.lock();
        defer participant.mutex.unlock();
        return self.listener;
    }

    pub fn setListener(self: *Publisher, listener: ?PublisherListener) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.listener = listener;
    }

    pub fn getParticipant(self: *Publisher) *Participant {
        return self.participant;
    }

    pub fn deinit(self: *Publisher, gpa: std.mem.Allocator) void {
        self.writers.deinit(gpa);
        if (self.partition_owned.len != 0) gpa.free(self.partition_owned);
        if (self.group_data_owned.len != 0) gpa.free(self.group_data_owned);
        if (self.default_partition_owned.len != 0) gpa.free(self.default_partition_owned);
        gpa.destroy(self);
    }
};

pub const Subscriber = struct {
    participant: *Participant,
    /// DDS instance handle.
    handle: [16]u8 = [_]u8{0} ** 16,
    qos: SubscriberQos = .{},
    partition_owned: []u8 = &.{},
    group_data_owned: []u8 = &.{},
    /// Default reader QoS used by `createDataReaderDefault`.
    default_reader_qos: qos.ReaderQos = .{},
    default_partition_owned: []u8 = &.{},
    readers: std.ArrayListUnmanaged(*LocalReader) = .empty,
    /// Publisher group coherent sets observed by this subscriber's readers.
    /// Guarded by the participant mutex.
    group_sets: std.ArrayListUnmanaged(GroupSet) = .empty,
    /// Nesting depth of `beginAccess` (DDS Subscriber.begin_access).
    access_depth: u32 = 0,
    /// Subscriber-level data/status listener.
    listener: ?SubscriberListener = null,

    pub fn createDataReader(
        self: *Subscriber,
        topic_name: []const u8,
        type_name: []const u8,
        options: participant_mod.ReaderOptions,
    ) !*LocalReader {
        var effective = options;
        if (effective.qos.partition.len == 0) effective.qos.partition = self.qos.partition;
        effective.qos.presentation = self.qos.presentation;
        effective.enabled = self.qos.autoenable_created_entities;
        const reader = try self.participant.createReader(topic_name, type_name, effective);
        self.participant.mutex.lock();
        self.readers.append(self.participant.gpa, reader) catch {
            reader.subscriber_ref = null;
            self.participant.mutex.unlock();
            self.participant.destroyReader(reader);
            return error.OutOfMemory;
        };
        reader.subscriber_ref = self;
        self.participant.mutex.unlock();
        return reader;
    }

    /// DDS `create_datareader` on a TopicDescription. A ContentFilteredTopic
    /// reader advertises the description's filter and keeps the description
    /// alive until the reader is deleted.
    pub fn createDataReaderOnTopicDescription(
        self: *Subscriber,
        description: participant_mod.TopicDescription,
        options: participant_mod.ReaderOptions,
    ) !*LocalReader {
        var effective = options;
        if (effective.qos.partition.len == 0) effective.qos.partition = self.qos.partition;
        effective.qos.presentation = self.qos.presentation;
        effective.enabled = self.qos.autoenable_created_entities;
        const reader = try self.participant.createReaderOnTopicDescription(description, effective);
        self.participant.mutex.lock();
        self.readers.append(self.participant.gpa, reader) catch {
            reader.subscriber_ref = null;
            self.participant.mutex.unlock();
            self.participant.destroyReader(reader);
            return error.OutOfMemory;
        };
        reader.subscriber_ref = self;
        self.participant.mutex.unlock();
        return reader;
    }

    /// DDS `get_default_datareader_qos`.
    pub fn getDefaultDataReaderQos(self: *Subscriber) qos.ReaderQos {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.default_reader_qos;
    }

    /// DDS `copy_from_topic_qos`: copy the topic-level policies into a reader
    /// QoS.
    pub fn copyFromTopicQos(self: *Subscriber, reader_qos: *qos.ReaderQos, topic_qos: topic_mod.TopicQos) void {
        _ = self;
        topic_mod.copyToReaderQos(reader_qos, topic_qos);
    }

    /// DDS `set_default_datareader_qos`; affects subsequent
    /// `createDataReaderDefault` calls.
    pub fn setDefaultDataReaderQos(self: *Subscriber, new_qos: qos.ReaderQos) !void {
        const partition_copy = try self.participant.gpa.dupe(u8, new_qos.partition);
        self.participant.mutex.lock();
        if (self.default_partition_owned.len != 0) self.participant.gpa.free(self.default_partition_owned);
        self.default_partition_owned = partition_copy;
        var qos_copy = new_qos;
        qos_copy.partition = partition_copy;
        self.default_reader_qos = qos_copy;
        self.participant.mutex.unlock();
    }

    /// DDS `create_datareader` with `DATAREADER_QOS_DEFAULT`.
    pub fn createDataReaderDefault(
        self: *Subscriber,
        topic_name: []const u8,
        type_name: []const u8,
    ) !*LocalReader {
        return self.createDataReader(topic_name, type_name, .{ .qos = self.getDefaultDataReaderQos() });
    }

    /// Update the subscriber QoS. Existing readers keep the QoS they were
    /// created with; readers created afterwards inherit the new partition,
    /// presentation and group data.
    pub fn setQos(self: *Subscriber, new_qos: SubscriberQos) !void {
        const participant = self.participant;
        const partition = try participant.gpa.dupe(u8, new_qos.partition);
        errdefer if (partition.len != 0) participant.gpa.free(partition);
        const group_data = try participant.gpa.dupe(u8, new_qos.group_data);
        errdefer if (group_data.len != 0) participant.gpa.free(group_data);
        var qos_copy = new_qos;
        qos_copy.partition = partition;
        qos_copy.group_data = group_data;

        participant.mutex.lock();
        const old_partition = self.partition_owned;
        const old_group = self.group_data_owned;
        self.qos = qos_copy;
        self.partition_owned = partition;
        self.group_data_owned = group_data;
        participant.mutex.unlock();

        if (old_partition.len != 0) participant.gpa.free(old_partition);
        if (old_group.len != 0) participant.gpa.free(old_group);
    }

    pub fn deleteDataReader(self: *Subscriber, reader: *LocalReader) void {
        self.participant.destroyReader(reader);
    }

    pub fn lookupDataReader(self: *Subscriber, topic_name: []const u8) ?*LocalReader {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        for (self.readers.items) |reader| {
            if (std.mem.eql(u8, reader.topic_name, topic_name)) return reader;
        }
        return null;
    }

    /// DDS `get_datareaders`: copy the readers created by this subscriber.
    pub fn getDataReaders(self: *Subscriber, gpa: std.mem.Allocator) ![]*LocalReader {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return gpa.dupe(*LocalReader, self.readers.items);
    }

    /// DDS `get_datareaders` with state masks: return the readers that
    /// currently hold at least one sample matching the requested states.
    pub fn getDataReadersWithStates(
        self: *Subscriber,
        gpa: std.mem.Allocator,
        sample_states: u8,
        view_states: u8,
        instance_states: u8,
    ) ![]*LocalReader {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        var out: std.ArrayListUnmanaged(*LocalReader) = .empty;
        errdefer out.deinit(gpa);
        for (self.readers.items) |reader| {
            if (!reader.isEnabled()) continue;
            reader.maybePurgeExpiredLocked(null);
            var i = reader.queue_head;
            while (i < reader.queue.items.len) : (i += 1) {
                if (sample_mod.queuedSampleMatches(
                    reader.queue.items[i],
                    sample_states,
                    view_states,
                    instance_states,
                )) {
                    try out.append(gpa, reader);
                    break;
                }
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// DDS `notify_datareaders`: invoke `on_data_available` for each reader.
    pub fn notifyDataReaders(self: *Subscriber) void {
        const gpa = self.participant.gpa;
        const readers = self.getDataReaders(gpa) catch return;
        defer gpa.free(readers);
        for (readers) |reader| {
            if (reader.listener) |listener| {
                if (listener.on_data_available) |callback| {
                    callback(listener.context, reader);
                    continue;
                }
            }
            var dispatched = false;
            if (self.listener) |listener| {
                if (listener.on_data_available) |callback| {
                    callback(listener.context, reader);
                    dispatched = true;
                }
            }
            if (!dispatched) {
                if (self.participant.config.listener) |listener| {
                    if (listener.on_data_available) |callback| callback(listener.context, reader);
                }
            }
        }
    }

    /// DDS `begin_access`: while an access is open, completed publisher
    /// coherent sets are held until `endAccess`.
    pub fn beginAccess(self: *Subscriber) !void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.access_depth += 1;
    }

    /// DDS `end_access`: close the innermost access and release every
    /// completed coherent set that was waiting for the application.
    pub fn endAccess(self: *Subscriber) !void {
        const participant = self.participant;
        participant.mutex.lock();
        if (self.access_depth == 0) {
            participant.mutex.unlock();
            return error.NoAccess;
        }
        self.access_depth -= 1;
        if (self.access_depth == 0) {
            self.releaseReadyGroupsLocked(participant, types.monotonicNanos(), false);
        }
        participant.mutex.unlock();
    }

    fn findGroupSetLocked(
        self: *Subscriber,
        prefix: types.GuidPrefix,
        set_id: i64,
        topic: ?[]const u8,
    ) ?*GroupSet {
        for (self.group_sets.items) |*set| {
            if (!set.prefix.eql(prefix) or set.set_id != set_id) continue;
            if (topic) |name| {
                const stored = set.topic orelse continue;
                if (std.mem.eql(u8, stored, name)) return set;
            } else if (set.topic == null) {
                return set;
            }
        }
        return null;
    }

    fn ensureGroupSetLocked(
        self: *Subscriber,
        prefix: types.GuidPrefix,
        set_id: i64,
        topic: ?[]const u8,
        now: i64,
    ) ?*GroupSet {
        if (self.findGroupSetLocked(prefix, set_id, topic)) |set| return set;
        const gpa = self.participant.gpa;
        var owned: ?[]u8 = null;
        if (topic) |name| {
            owned = gpa.dupe(u8, name) catch return null;
        }
        self.group_sets.append(gpa, .{
            .prefix = prefix,
            .set_id = set_id,
            .topic = owned,
            .first_seen_ns = now,
        }) catch {
            if (owned) |buf| gpa.free(buf);
            return null;
        };
        return &self.group_sets.items[self.group_sets.items.len - 1];
    }

    /// Record that `writer` contributed a member to a publisher group set.
    /// The participant mutex must be held.
    pub fn noteGroupMemberLocked(
        self: *Subscriber,
        prefix: types.GuidPrefix,
        set_id: i64,
        writer: types.Guid,
        topic: ?[]const u8,
        now: i64,
    ) void {
        const set = self.ensureGroupSetLocked(prefix, set_id, topic, now) orelse return;
        if (set.writerState(writer) != null) return;
        set.writers.append(self.participant.gpa, .{ .guid = writer }) catch {};
    }

    /// Record a writer's end-of-coherent-set marker for a group set. The
    /// participant mutex must be held.
    pub fn noteGroupEndLocked(
        self: *Subscriber,
        prefix: types.GuidPrefix,
        set_id: i64,
        writer: types.Guid,
        end_sn: i64,
        topic: ?[]const u8,
        now: i64,
    ) void {
        const set = self.ensureGroupSetLocked(prefix, set_id, topic, now) orelse return;
        for (set.writers.items) |*state| {
            if (state.guid.eql(writer)) {
                state.end_sn = end_sn;
                state.closed = true;
                return;
            }
        }
        set.writers.append(self.participant.gpa, .{
            .guid = writer,
            .end_sn = end_sn,
            .closed = true,
        }) catch {};
    }

    /// Release every group set whose writers have all closed. The participant
    /// mutex must be held.
    pub fn releaseReadyGroupsLocked(self: *Subscriber, participant: *Participant, now: i64, force: bool) void {
        if (!force and self.access_depth > 0 and self.qos.presentation.access_scope != .instance) return;
        var index: usize = 0;
        while (index < self.group_sets.items.len) {
            const set = &self.group_sets.items[index];
            var release = force or set.ready();
            if (release) {
                for (self.readers.items) |reader| {
                    if (!reader.qos.presentation.coherent_access) continue;
                    if (!self.readerInScope(reader, set)) continue;
                    if (!participant.canReleaseGroupLocked(reader, set)) {
                        release = false;
                        break;
                    }
                }
            }
            if (!release) {
                index += 1;
                continue;
            }
            self.releaseGroupLocked(participant, set, now, force);
            const removed = self.group_sets.swapRemove(index);
            self.freeGroupSet(removed);
        }
    }

    /// Force-release group sets that have been buffered longer than
    /// `timeout_ns`. The participant mutex must be held.
    pub fn expireGroupsLocked(
        self: *Subscriber,
        participant: *Participant,
        now: i64,
        timeout_ns: i64,
    ) void {
        var index: usize = 0;
        while (index < self.group_sets.items.len) {
            const set = &self.group_sets.items[index];
            if (now - set.first_seen_ns < timeout_ns) {
                index += 1;
                continue;
            }
            self.releaseGroupLocked(participant, set, now, true);
            const removed = self.group_sets.swapRemove(index);
            self.freeGroupSet(removed);
        }
    }

    fn releaseGroupLocked(
        self: *Subscriber,
        participant: *Participant,
        set: *const GroupSet,
        now: i64,
        force: bool,
    ) void {
        for (self.readers.items) |reader| {
            if (!reader.qos.presentation.coherent_access) continue;
            if (!self.readerInScope(reader, set)) continue;
            participant.releaseGroupLocked(reader, set, now, force);
        }
    }

    fn readerInScope(self: *const Subscriber, reader: *const LocalReader, set: *const GroupSet) bool {
        switch (self.qos.presentation.access_scope) {
            .group => return true,
            .topic => {
                const topic = set.topic orelse reader.topic_name;
                return std.mem.eql(u8, reader.topic_name, topic);
            },
            .instance => return false,
        }
    }

    fn freeGroupSet(self: *Subscriber, set: GroupSet) void {
        var writers = set.writers;
        writers.deinit(self.participant.gpa);
        if (set.topic) |topic| self.participant.gpa.free(topic);
    }

    /// Drop group-set state for a remote writer that disappeared.
    pub fn dropGroupWriterLocked(self: *Subscriber, guid: types.Guid) void {
        var index: usize = 0;
        while (index < self.group_sets.items.len) {
            const set = &self.group_sets.items[index];
            var writer_index: usize = 0;
            var removed = false;
            while (writer_index < set.writers.items.len) {
                if (set.writers.items[writer_index].guid.eql(guid)) {
                    _ = set.writers.swapRemove(writer_index);
                    removed = true;
                } else {
                    writer_index += 1;
                }
            }
            if (removed and set.writers.items.len == 0) {
                const gone = self.group_sets.swapRemove(index);
                self.freeGroupSet(gone);
            } else {
                index += 1;
            }
        }
    }

    pub fn deleteContainedEntities(self: *Subscriber) void {
        while (true) {
            self.participant.mutex.lock();
            const reader = if (self.readers.items.len > 0)
                self.readers.items[self.readers.items.len - 1]
            else
                null;
            self.participant.mutex.unlock();
            const r = reader orelse break;
            self.participant.destroyReader(r);
        }
    }

    pub fn getQos(self: *const Subscriber) SubscriberQos {
        return self.qos;
    }

    pub fn getListener(self: *const Subscriber) ?SubscriberListener {
        const participant = self.participant;
        participant.mutex.lock();
        defer participant.mutex.unlock();
        return self.listener;
    }

    pub fn setListener(self: *Subscriber, listener: ?SubscriberListener) void {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        self.listener = listener;
    }

    pub fn getParticipant(self: *Subscriber) *Participant {
        return self.participant;
    }

    pub fn deinit(self: *Subscriber, gpa: std.mem.Allocator) void {
        for (self.group_sets.items) |set| {
            var writers = set.writers;
            writers.deinit(gpa);
            if (set.topic) |topic| gpa.free(topic);
        }
        self.group_sets.deinit(gpa);
        self.readers.deinit(gpa);
        if (self.partition_owned.len != 0) gpa.free(self.partition_owned);
        if (self.group_data_owned.len != 0) gpa.free(self.group_data_owned);
        if (self.default_partition_owned.len != 0) gpa.free(self.default_partition_owned);
        gpa.destroy(self);
    }
};
