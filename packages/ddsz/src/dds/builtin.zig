//! Built-in discovery topic readers (DCPSParticipant, DCPSTopic,
//! DCPSPublication and DCPSSubscription) fed by the participant's SPDP/SEDP
//! state.
//!
//! Samples carry owned copies of the discovery data. A dispose is represented
//! by `alive = false` for the same key, mirroring the DDS builtin topics.

const std = @import("std");
const types = @import("../rtps/types.zig");
const qos = @import("qos.zig");
const sedp = @import("../discovery/sedp.zig");
const participant_mod = @import("participant.zig");

pub const Kind = enum { participant, topic, publication, subscription };

/// DCPSTopic sample synthesized from the first and last remote endpoint that
/// uses a topic, matching how CycloneDDS derives topic discovery from SEDP.
pub const TopicSample = struct {
    name: []u8,
    type_name: []u8,
    alive: bool = true,
};

pub const ParticipantSample = struct {
    guid_prefix: types.GuidPrefix,
    lease_duration: types.Duration = types.Duration.fromMillis(0),
    metatraffic_unicast: ?types.Locator = null,
    default_unicast: ?types.Locator = null,
    name: []u8,
    user_data: []u8,
    alive: bool = true,
};

pub const EndpointSample = struct {
    guid: types.Guid,
    participant_guid: types.Guid,
    kind: sedp.EndpointKind,
    topic_name: []u8,
    type_name: []u8,
    partition: []u8,
    reliability: qos.ReliabilityKind = .best_effort,
    durability: qos.DurabilityKind = .volatile_,
    deadline: types.Duration = types.Duration.infinite,
    lifespan: types.Duration = types.Duration.infinite,
    ownership: qos.OwnershipKind = .shared,
    ownership_strength: i32 = 0,
    destination_order: qos.DestinationOrderKind = .reception,
    presentation: qos.Presentation = .{},
    durability_service: qos.DurabilityService = .{},
    unicast: ?types.Locator = null,
    multicast: ?types.Locator = null,
    alive: bool = true,
};

pub const Sample = union(Kind) {
    participant: ParticipantSample,
    topic: TopicSample,
    publication: EndpointSample,
    subscription: EndpointSample,
};

pub fn freeSample(gpa: std.mem.Allocator, sample: Sample) void {
    switch (sample) {
        .participant => |value| {
            gpa.free(value.name);
            gpa.free(value.user_data);
        },
        .topic => |value| {
            gpa.free(value.name);
            gpa.free(value.type_name);
        },
        .publication => |value| {
            gpa.free(value.topic_name);
            gpa.free(value.type_name);
            gpa.free(value.partition);
        },
        .subscription => |value| {
            gpa.free(value.topic_name);
            gpa.free(value.type_name);
            gpa.free(value.partition);
        },
    }
}

pub const Reader = struct {
    participant: *participant_mod.Participant,
    kind: Kind,
    /// DDS instance handle.
    handle: [16]u8 = [_]u8{0} ** 16,
    queue: std.ArrayListUnmanaged(Sample) = .empty,
    fd: i32 = -1,

    pub fn take(self: *Reader) ?Sample {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        if (self.queue.items.len == 0) return null;
        return self.queue.orderedRemove(0);
    }

    pub fn count(self: *Reader) usize {
        self.participant.mutex.lock();
        defer self.participant.mutex.unlock();
        return self.queue.items.len;
    }

    /// Block until a sample is queued or the timeout expires.
    pub fn waitForData(self: *Reader, timeout_ms: i32) bool {
        const infinite = timeout_ms < 0;
        const deadline = types.monotonicNanos() + @as(i64, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            self.participant.mutex.lock();
            const has = self.queue.items.len > 0;
            self.participant.mutex.unlock();
            if (has) return true;
            if (!infinite and types.monotonicNanos() >= deadline) return false;
            if (self.fd < 0) {
                _ = std.os.linux.nanosleep(&std.os.linux.timespec{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
                continue;
            }
            const wait_ms: i32 = if (infinite)
                1000
            else
                @intCast(@max(1, @divTrunc(deadline - types.monotonicNanos(), std.time.ns_per_ms)));
            var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.posix.poll(&fds, wait_ms) catch return false;
            if ((fds[0].revents & std.posix.POLL.IN) != 0) {
                var counter: u64 = 0;
                _ = std.posix.read(self.fd, std.mem.asBytes(&counter)) catch {};
            }
        }
    }

    /// Queue a sample. The reader takes ownership; on allocation failure the
    /// sample is freed.
    pub fn enqueue(self: *Reader, sample: Sample) void {
        self.queue.append(self.participant.gpa, sample) catch {
            freeSample(self.participant.gpa, sample);
            return;
        };
        if (self.fd >= 0) {
            const one: u64 = 1;
            _ = std.os.linux.write(self.fd, std.mem.asBytes(&one), @sizeOf(u64));
        }
    }

    pub fn deinit(self: *Reader, gpa: std.mem.Allocator) void {
        for (self.queue.items) |sample| freeSample(gpa, sample);
        self.queue.deinit(gpa);
        if (self.fd >= 0) _ = std.os.linux.close(self.fd);
        self.fd = -1;
        gpa.destroy(self);
    }
};
