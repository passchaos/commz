//! Same-host DDS user-data acceleration over the shared-memory IPC package.
//!
//! Writers publish an envelope (sample identity, source timestamp, inline QoS
//! and payload) into a per-topic IPC topic. Local readers poll the topic and
//! enqueue the payload directly, bypassing the UDP/TCP RTPS data path. Remote
//! peers still use normal RTPS. Both ends must enable `Config.local_ipc`.
const std = @import("std");
const ipc = @import("ipc");
const discovery = @import("discovery");
const types = @import("rtps/types.zig");
const qos_mod = @import("dds/qos.zig");
const reader_mod = @import("dds/reader.zig");
const writer_mod = @import("dds/writer.zig");
const parameter = @import("rtps/parameter.zig");
const capability_mod = @import("local_ipc/capability.zig");
const mapping_budget_mod = @import("local_ipc/mapping_budget.zig");
const lifecycle = @import("local_ipc/lifecycle.zig");
const wakeup = @import("local_ipc/wakeup.zig");
const GenerationLease = @import("local_ipc/generation_lease.zig").Lease;
const replacement = @import("local_ipc/replacement.zig");

const LocalReader = reader_mod.LocalReader;
const LocalWriter = writer_mod.LocalWriter;

const magic: u32 = 0x43445A31; // "CDZ1"
/// Batch envelope: one IPC sample carries several consecutive DDS samples.
const magic_batch: u32 = 0x43445A32; // "CDZ2"
/// Lean direct-topic envelope: the sample metadata lives in the block
/// header's scratch fields (32-byte metadata + the unused `next_free` word),
/// so a take touches only the header line and the payload line.
const magic_lean: u32 = 0x43445A33; // "CDZ3"
/// Stamped into the same scratch fields for direct-topic samples that keep
/// the payload-area envelope (inline QoS or batches), so a stale lean marker
/// is never misread as the current sample's layout.
const magic_legacy: u32 = 0x43445A34; // "CDZ4"
const version: u16 = 1;
/// Envelope header size. Rounded to a cache line so the user payload after it
/// stays 64-byte aligned in every block; the trailing bytes are padding.
const header_len: usize = 64;
const batch_header_len: usize = 64;

/// Result of an application-thread drain of one reader subscription.
pub const ReaderPoll = enum {
    /// The reader has no local shared-memory subscription.
    no_subscription,
    /// The subscription exists but had no sample ready.
    empty,
    /// At least one sample was queued to the reader.
    delivered,
};

const ReaderSlot = struct {
    reader: *LocalReader,
    subscriber: ipc.shm.topic.Subscriber,
};

const WakeTarget = struct {
    topic: *ipc.shm.topic.Topic,
    name: []u8,
    registration_generation: u32 = 0,
    last_seen_ns: i64 = 0,
};

/// Wake mappings are consumed and maintained under the bus mutex.
const max_wake_targets = 16;

const Entry = struct {
    topic: *ipc.shm.topic.Topic,
    lease: *GenerationLease,
    type_name: []const u8,
    /// Registry name of the data topic; also the reader registration key.
    ipc_name: []u8,
    /// Deterministic base name. Growth appends `_g<N>` and points the
    /// `<base>.cur` registry file at the newest generation.
    base_ipc_name: []u8,
    /// IPC QoS and payload budget used to create the topic; a grown
    /// generation reuses them with a larger block size.
    qos: ipc.core.qos.Qos,
    payload_hint: u32,
    /// Current generation: 0 is the base segment, N is `<base>_g<N>`.
    generation: u32 = 0,
    /// Retired generations stay mapped while local writer/received pins or
    /// detached borrower tokens still refer to them.
    retired_topics: std.ArrayListUnmanaged(*GenerationLease) = .empty,
    /// Throttle for reader-side generation checks (monotonic ns; bus lock).
    last_gen_check_ns: i64 = 0,
    /// Throttle for the direct-topic dead-borrower sweep. The sweep probes
    /// process identities, so it must not run on every step.
    direct_reap_ns: i64 = 0,
    follow_generation_notice: bool = false,
    reader_slots: std.ArrayListUnmanaged(ReaderSlot) = .empty,
    /// All local readers requesting this native topic, including fallback.
    readers: std.ArrayListUnmanaged(*LocalReader) = .empty,
    /// Reader wake topics discovered from the registry directory.
    wake_targets: [max_wake_targets]WakeTarget = undefined,
    wake_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    wake_scan_ns: i64 = 0,
    /// Writers registered on this topic (lean topics allow exactly one).
    writer_count: u32 = 0,
    degraded: bool = false,
    /// Native registered writers; pointers are removed before endpoint free.
    writers: std.ArrayListUnmanaged(*LocalWriter) = .empty,
};

/// How often a writer rescans the reader registrations for wake topics.
const wake_scan_interval_ns = 100 * std.time.ns_per_ms;
/// How often the direct-topic dead-borrower sweep may probe process
/// identities. Explicit reaps stay immediate.
const direct_reap_interval_ns = 100 * std.time.ns_per_ms;
/// Throttle for reader-side generation checks (cross-process growth).
const gen_check_interval_ns = 100 * std.time.ns_per_ms;

pub const Bus = struct {
    allocator: std.mem.Allocator,
    domain_id: u32,
    registry: discovery.fs_registry.Registry,
    registry_dir: []u8,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    mutex: std.atomic.Mutex = .unlocked,
    /// Payload budget used when the writer does not advertise a type size.
    default_max_payload: u32,
    /// Complete per-topic mapping limit, including metadata and padding.
    block_budget: u64,
    budget: mapping_budget_mod.Budget,
    /// Single-writer/single-reader fast path: topics use the IPC flat free
    /// list, single-reference blocks and the non-fanout ring. A second local
    /// writer or reader, a late-joining reader with queued samples, or a
    /// reader that leaves and rejoins degrades the topic to the UDP path
    /// instead of mixing producers or replaying stale samples.
    lean: bool = false,
    /// Dynamic segment growth: a sample that does not fit the topic's block
    /// creates a new generation of the segment with a power-of-two block
    /// size, migrates local readers and advertises it through the registry
    /// so readers in other processes follow. Opt-in.
    grow: bool = false,
    /// Samples at or above this payload size are delivered zero-copy: the
    /// reader queue keeps the shared block instead of copying it into its
    /// arena. Smaller samples are copied because the block refcount and
    /// per-entry bookkeeping cost more than the copy. Set to 0 to force
    /// zero-copy for every sample.
    zero_copy_threshold: u32,
    /// Per-participant wake topic shared with same-host writers.
    wake_topic: ?*ipc.shm.topic.Topic = null,
    wake_name: ?[]u8 = null,
    generation_notice: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Samples published into local IPC topics.
    published: u64 = 0,
    /// Samples published from a caller-provided write loan (zero-copy send).
    loans_published: u64 = 0,
    /// Samples delivered to local readers through IPC.
    received: u64 = 0,

    pub fn create(
        allocator: std.mem.Allocator,
        domain_id: u32,
        registry_dir: ?[]const u8,
        default_max_payload: u32,
        block_budget: u64,
        total_budget: u64,
        zero_copy_threshold: u32,
        lean: bool,
        grow: bool,
    ) !*Bus {
        const dir = if (registry_dir) |value|
            try allocator.dupe(u8, value)
        else
            try std.fmt.allocPrint(allocator, "/tmp/commz-ddsz-{d}-{d}", .{
                std.os.linux.getuid(),
                domain_id,
            });
        errdefer allocator.free(dir);
        const bus = try allocator.create(Bus);
        bus.* = .{
            .allocator = allocator,
            .domain_id = domain_id,
            .registry = discovery.fs_registry.Registry.init(allocator, dir),
            .registry_dir = dir,
            .default_max_payload = default_max_payload,
            .block_budget = block_budget,
            .budget = .{ .limit = total_budget },
            .zero_copy_threshold = zero_copy_threshold,
            .lean = lean,
            .grow = grow,
        };
        errdefer allocator.destroy(bus);
        wakeup.create(bus);
        return bus;
    }

    pub fn deinit(self: *Bus) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |map_entry| {
            const entry = map_entry.value_ptr.*;
            if (entry.reader_slots.items.len != 0) self.removeReaderRegistration(entry);
            wakeup.releaseTargetsLocked(self, entry);
            for (entry.reader_slots.items) |*slot| slot.subscriber.deinit();
            entry.reader_slots.deinit(self.allocator);
            entry.readers.deinit(self.allocator);
            entry.writers.deinit(self.allocator);
            entry.lease.deinit(self.allocator);
            for (entry.retired_topics.items) |retired| retired.deinit(self.allocator);
            entry.retired_topics.deinit(self.allocator);
            self.allocator.free(entry.type_name);
            self.allocator.free(entry.ipc_name);
            self.allocator.free(entry.base_ipc_name);
            self.allocator.destroy(entry);
            self.allocator.free(map_entry.key_ptr.*);
        }
        self.entries.deinit(self.allocator);
        wakeup.destroyOwned(self);
        self.allocator.free(self.registry_dir);
        self.allocator.destroy(self);
    }

    pub const MemoryStats = struct { limit: u64, mapped_bytes: u64, peak_bytes: u64, retired_generations: usize };

    pub fn memoryStats(self: *Bus) MemoryStats {
        self.lock();
        defer self.mutex.unlock();
        var retired: usize = 0;
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |entry| retired += entry.*.retired_topics.items.len;
        return .{ .limit = self.budget.limit, .mapped_bytes = self.budget.mapped, .peak_bytes = self.budget.peak, .retired_generations = retired };
    }

    fn pruneRetiredLocked(self: *Bus) void {
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |entry| {
            var index: usize = 0;
            while (index < entry.*.retired_topics.items.len) {
                const lease = entry.*.retired_topics.items[index];
                const topic = lease.topic;
                if (!lease.idle()) {
                    index += 1;
                    continue;
                }
                _ = entry.*.retired_topics.swapRemove(index);
                self.budget.release(topic.segment.mappedSize());
                lease.deinit(self.allocator);
            }
            if (entry.*.retired_topics.items.len == 0 and entry.*.retired_topics.capacity != 0) {
                entry.*.retired_topics.deinit(self.allocator);
                entry.*.retired_topics = .empty;
            }
        }
    }

    fn lock(self: *Bus) void {
        var spins: u32 = 0;
        while (!self.mutex.tryLock()) {
            spins += 1;
            if (spins < 64) {
                std.atomic.spinLoopHint();
            } else {
                _ = std.os.linux.sched_yield();
            }
        }
    }

    pub fn registerWriter(self: *Bus, writer: *LocalWriter) void {
        const entry = self.ensureEntry(writer.topic_name, writer.type_name, mapWriterQos(writer.qos), writer.type_max_size) catch return;
        self.lock();
        defer self.mutex.unlock();
        writer.ipc_segment_id = entry.topic.segmentId();
        writer.ipc_segment_generation = entry.topic.header.generation;
        lifecycle.registerWriterLocked(self, entry, writer);
    }

    pub fn unregisterWriter(self: *Bus, writer: *LocalWriter) void {
        self.lock();
        defer self.mutex.unlock();
        const entry = self.entries.get(writer.topic_name) orelse return;
        lifecycle.unregisterWriterLocked(entry, writer);
    }

    pub fn registerReader(self: *Bus, reader: *LocalReader) void {
        const entry = self.ensureEntry(reader.topic_name, reader.type_name, mapReaderQos(reader.qos), reader.type_max_size) catch return;
        self.lock();
        defer self.mutex.unlock();
        for (entry.readers.items) |registered| if (registered == reader) return;
        entry.readers.append(self.allocator, reader) catch return;
        self.maybeMigrateLocked(entry);
        if (self.lean and entry.readers.items.len > 1) {
            entry.degraded = true;
            return;
        }
        if (entry.degraded) self.recoverEntryLocked(entry) catch return;
        for (entry.reader_slots.items) |slot| if (slot.reader == reader) return;
        if (self.lean) {
            // A shared non-fanout ring cannot drop samples published before
            // this reader joined, and a degraded topic has no bus delivery.
            // Fall back to UDP in both cases.
            if (entry.degraded or entry.topic.ring.len() != 0) {
                entry.degraded = true;
                return;
            }
        }
        entry.reader_slots.ensureUnusedCapacity(self.allocator, 1) catch {
            entry.degraded = true;
            return;
        };
        var subscriber = entry.topic.subscribe() catch {
            entry.degraded = true;
            return;
        };
        if (self.lean and entry.reader_slots.items.len != 0) {
            // One shared ring cannot fan out; keep every local reader on the
            // UDP path instead of stealing samples from the first reader.
            subscriber.deinit();
            entry.degraded = true;
            return;
        }
        const first = entry.reader_slots.items.len == 0;
        entry.reader_slots.append(self.allocator, .{ .reader = reader, .subscriber = subscriber }) catch {
            subscriber.deinit();
            entry.degraded = true;
            return;
        };
        reader.bus_slot_entry = entry;
        reader.bus_slot_index = @intCast(entry.reader_slots.items.len - 1);
        reader.requestIpcAnnouncement();
        // Tell same-host writers which shared futex wakes this participant.
        if (first) self.writeReaderRegistration(entry);
    }

    pub fn unregisterReader(self: *Bus, reader: *LocalReader) void {
        self.lock();
        defer self.mutex.unlock();
        const entry = self.entries.get(reader.topic_name) orelse return;
        for (entry.readers.items, 0..) |candidate, index| {
            if (candidate != reader) continue;
            _ = entry.readers.swapRemove(index);
            break;
        }
        if (lifecycle.unregisterReaderLocked(self, entry, reader)) self.removeReaderRegistration(entry);
    }

    /// Called from endpoint discovery before it takes the participant mutex.
    pub fn endpointCapability(self: *Bus, topic_name: []const u8, guid: types.Guid, is_reader: bool) ?capability_mod.Capability {
        self.lock();
        defer self.mutex.unlock();
        const entry = self.entries.get(topic_name) orelse return null;
        if (entry.degraded) return null;
        if (is_reader) {
            for (entry.reader_slots.items) |slot| {
                if (!slot.reader.guid.eql(guid)) continue;
                return .{
                    .segment_id = slot.subscriber.topic.segmentId(),
                    .segment_generation = slot.subscriber.topic.header.generation,
                    .slot_index = if (slot.subscriber.fanout or slot.subscriber.direct_token != null) slot.subscriber.slot_index else capability_mod.legacy_slot,
                    .slot_generation = if (slot.subscriber.fanout or slot.subscriber.direct_token != null) slot.subscriber.slot_generation else 0,
                };
            }
            return null;
        }
        var registered = false;
        for (entry.writers.items) |writer| {
            if (writer.guid.eql(guid)) {
                registered = true;
                break;
            }
        }
        if (!registered) return null;
        return .{
            .segment_id = entry.topic.segmentId(),
            .segment_generation = entry.topic.header.generation,
            .slot_index = capability_mod.legacy_slot,
            .slot_generation = 0,
        };
    }

    pub fn readerReady(self: *Bus, writer: *LocalWriter, capability: capability_mod.Capability) bool {
        // Route checks may hold the participant mutex; never wait for the
        // bus, whose receive path can be waiting for that same mutex.
        if (!self.mutex.tryLock()) return false;
        defer self.mutex.unlock();
        const opaque_entry = writer.bus_entry orelse return false;
        const entry: *Entry = @ptrCast(@alignCast(opaque_entry));
        return !entry.degraded and capability.matches(entry.topic);
    }

    /// Lock-free route check for a single-threaded participant. Entry records
    /// and retired topics outlive the check, and the caller is the only
    /// thread that can change the route.
    pub fn readerReadyUnlocked(_: *Bus, writer: *LocalWriter, capability: capability_mod.Capability) bool {
        const opaque_entry = writer.bus_entry orelse return false;
        const entry: *Entry = @ptrCast(@alignCast(opaque_entry));
        return !entry.degraded and capability.matches(entry.topic);
    }

    pub fn writerReady(self: *Bus, reader: *LocalReader, capability: capability_mod.Capability) bool {
        if (!self.mutex.tryLock()) return false;
        defer self.mutex.unlock();
        const opaque_entry = reader.bus_slot_entry orelse return false;
        const entry: *Entry = @ptrCast(@alignCast(opaque_entry));
        return !entry.degraded and capability.matchesSegment(entry.topic);
    }

    pub fn hasInProcessReaders(self: *Bus, writer: *LocalWriter) bool {
        if (!self.mutex.tryLock()) return false;
        defer self.mutex.unlock();
        const opaque_entry = writer.bus_entry orelse return false;
        const entry: *Entry = @ptrCast(@alignCast(opaque_entry));
        return !entry.degraded and entry.reader_slots.items.len != 0;
    }

    fn makeDir(path: [*:0]const u8) void {
        if (std.c.mkdir(path, 0o755) == 0) return;
        if (std.c.opendir(path)) |dir| _ = std.c.closedir(dir);
    }

    fn writeReaderRegistration(self: *Bus, entry: *Entry) void {
        const wake_name = self.wake_name orelse return;
        var readers_buf: [512]u8 = undefined;
        const readers = std.fmt.bufPrintZ(&readers_buf, "{s}/readers", .{self.registry_dir}) catch return;
        makeDir(readers.ptr);
        var dir_buf: [512]u8 = undefined;
        const dir_path = std.fmt.bufPrintZ(&dir_buf, "{s}/readers/{s}", .{
            self.registry_dir,
            entry.ipc_name,
        }) catch return;
        makeDir(dir_path.ptr);
        var path_buf: [640]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "{s}/readers/{s}/{s}", .{
            self.registry_dir,
            entry.ipc_name,
            wake_name,
        }) catch return;
        const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true };
        const fd = std.c.open(path.ptr, flags, @as(c_uint, 0o600));
        if (fd < 0) return;
        _ = std.c.close(fd);
    }

    fn removeReaderRegistration(self: *Bus, entry: *Entry) void {
        const wake_name = self.wake_name orelse return;
        var path_buf: [640]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "{s}/readers/{s}/{s}", .{
            self.registry_dir,
            entry.ipc_name,
            wake_name,
        }) catch return;
        _ = std.c.unlink(path.ptr);
    }

    /// Rescan reader registrations and attach wake topics for this entry.
    /// Called with the bus lock held.
    fn refreshWakeTargetsLocked(self: *Bus, entry: *Entry) void {
        wakeup.refreshLocked(self, entry);
    }

    /// Periodic maintenance from `Participant.step`: discover new local
    /// readers so their reactor can be woken on the next publish.
    pub fn tick(self: *Bus) void {
        const now = types.monotonicNanos();
        self.lock();
        defer self.mutex.unlock();
        _ = self.acceptGenerationNoticeLocked();
        self.pruneRetiredLocked();
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |entry_ptr| {
            const entry = entry_ptr.*;
            if (entry.topic.arena.recover_direct and
                (entry.direct_reap_ns == 0 or now - entry.direct_reap_ns >= direct_reap_interval_ns))
            {
                entry.direct_reap_ns = now;
                _ = entry.topic.reapDeadSubscribers();
            }
            if (entry.wake_scan_ns == 0 or now - entry.wake_scan_ns >= wake_scan_interval_ns) {
                entry.wake_scan_ns = now;
                if (entry.topic.arena.recoverable) _ = entry.topic.reapDeadSubscribers();
                self.refreshWakeTargetsLocked(entry);
            }
            self.maybeMigrateLocked(entry);
            if (entry.degraded) self.recoverEntryLocked(entry) catch {};
        }
    }

    fn notifyEntryReaders(_: *Bus, entry: *Entry) void {
        // Native publishers and maintenance hold the bus mutex while using
        // these mappings, allowing stale wake targets to be retired safely.
        const count = entry.wake_count.load(.acquire);
        for (entry.wake_targets[0..count]) |target| target.topic.notifyWaiters();
    }

    fn generationNoticePending(self: *Bus) bool {
        const topic = self.wake_topic orelse return false;
        return topic.header.membership_epoch.load(.acquire) != self.generation_notice.load(.acquire);
    }

    fn acceptGenerationNoticeLocked(self: *Bus) bool {
        if (!self.generationNoticePending()) return false;
        const topic = self.wake_topic.?;
        self.generation_notice.store(topic.header.membership_epoch.load(.acquire), .release);
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |entry| {
            entry.*.last_gen_check_ns = 0;
            entry.*.follow_generation_notice = true;
        }
        return true;
    }

    fn notifyGenerationReaders(_: *Bus, entry: *Entry) void {
        // Wake topics carry no data or subscribers. Their membership word
        // is a generation-change notice, followed by the existing futex.
        for (entry.wake_targets[0..entry.wake_count.load(.acquire)]) |target| {
            _ = target.topic.header.membership_epoch.fetchAdd(1, .acq_rel);
            target.topic.notifyWaiters();
        }
    }

    pub fn wakeSequence(self: *Bus) u32 {
        const topic = self.wake_topic orelse return 0;
        return topic.wakeSequence();
    }

    /// Wait for a wake after registering as a waiter and rechecking the bus.
    /// Returns true when the recheck delivered a sample. The register-before-
    /// poll order lets publishers skip the wake sequence when nobody waits.
    pub fn waitWake(self: *Bus, observed: u32, timeout_ns: ?u64) bool {
        const topic = self.wake_topic orelse return false;
        topic.registerWaiter();
        defer topic.unregisterWaiter();
        if (self.poll()) return true;
        topic.waitForWakeRegistered(observed, timeout_ns);
        return false;
    }

    /// Wake a participant thread blocked in `waitWake` (used on shutdown).
    pub fn notifyWakeWaiters(self: *Bus) void {
        if (self.wake_topic) |topic| topic.notifyWaiters();
    }

    pub fn hasWakeTopic(self: *const Bus) bool {
        return self.wake_topic != null;
    }

    const TopicPlan = struct {
        block_size: u64,
        block_count: u64,
        ring_capacity: u64,
        qos: ipc.core.qos.Qos,
        spsc: bool,
        max_subscribers: u32,
        subscriber_overflow: ipc.core.qos.OverflowPolicy,
    };

    /// Shared topic-geometry computation for creation and growth.
    fn planTopic(self: *Bus, qos: ipc.core.qos.Qos, payload_hint: u32, block_size_override: ?u64) !TopicPlan {
        const hint: u64 = @max(@as(u64, payload_hint), 1);
        // A cache-line stride keeps every block's payload 64-byte aligned,
        // which the multi-KiB copies on the large-payload ring depend on.
        const block_size = block_size_override orelse std.mem.alignForward(
            u64,
            @max(@as(u64, 4096), hint + header_len + 256),
            ipc.abi.cache_line_bytes,
        );
        // The IPC ring is a transport buffer, not the DDS history; a deep QoS
        // depth must not turn into a huge mapping.
        const depth: u64 = @min(@max(@as(u64, qos.depth), 8), 1024);
        // Keep one topic's data area bounded: a deep reliable history must not
        // turn into a multi-gigabyte mapping when blocks are large.
        const max_blocks: u64 = self.block_budget / block_size;
        if (max_blocks == 0) return error.MemoryBudgetExceeded;
        const block_count: u64 = @min(@max(depth * 2, 8), max_blocks);
        // The ring requires a power-of-two capacity; the block pool does not.
        const ring_capacity: u64 = @max(@as(u64, 2), std.math.floorPowerOfTwo(u64, block_count));
        // A lean topic is a transport buffer with one producer and one
        // consumer. The single direct block makes the block state the queue:
        // publish and take are one release store each. keep_all/block/lifespan
        // none are the direct-handoff eligibility conditions; the writer
        // spins briefly when the reader still holds the block.
        var ipc_qos = qos;
        var lean_block_count = block_count;
        var lean_ring_capacity = ring_capacity;
        // The single direct block handoff wins for latency-sized payloads;
        // multi-MiB blocks keep the lean ring so the writer never waits for a
        // long copy to release the one block. The cutoff keeps the reader's
        // hold time (validate + copy of the payload) well under the 200 us
        // writer spin: a 1.25 MiB block is held for roughly 120 us at the
        // 20-30 GiB/s copies this transport sees. A requested history depth
        // above one asks for a transport buffer: the lean ring then pipelines
        // handoffs instead of serializing them on the single block.
        const lean_direct = self.lean and block_size <= 1280 * 1024 and qos.depth <= 1;
        if (self.lean) {
            ipc_qos.history = .keep_all;
            ipc_qos.lifespan_ns = null;
            if (lean_direct) {
                ipc_qos.overflow = .block;
                lean_block_count = 1;
                lean_ring_capacity = 2;
            } else {
                ipc_qos.overflow = .drop_newest;
                // The lean ring is a latency transport, not a history buffer:
                // a two-block pool keeps multi-MiB samples cache-resident
                // and stops a 100 MiB topic from reserving gigabytes. Small
                // blocks honor the requested depth so a throughput consumer
                // can pipeline handoffs, capped at 128 blocks (512 KiB at
                // 4 KiB blocks) so a large writer depth does not turn into a
                // multi-megabyte mapping.
                lean_block_count = @min(lean_block_count, if (block_size > 1280 * 1024) @as(u64, 2) else 128);
                lean_ring_capacity = @max(2, std.math.floorPowerOfTwo(u64, lean_block_count));
            }
        }
        var plan: TopicPlan = .{
            .block_size = block_size,
            .block_count = lean_block_count,
            .ring_capacity = lean_ring_capacity,
            .qos = ipc_qos,
            .spsc = lean_direct,
            .max_subscribers = if (self.lean) 1 else 8,
            .subscriber_overflow = if (self.lean) .drop_newest else .drop_oldest,
        };
        while (true) {
            const layout = try ipc.abi.Layout.computeWithActors(plan.block_size, plan.block_count, plan.ring_capacity, plan.max_subscribers, 0, 0, ipc.abi.cache_line_bytes, std.heap.page_size_min, plan.spsc and plan.block_count == 1);
            if (try ipc.shm.segment.Segment.mappingSizeFor(layout.total_size) <= self.block_budget) return plan;
            if (plan.block_count <= 1) return error.MemoryBudgetExceeded;
            plan.block_count -= 1;
            plan.ring_capacity = @max(2, std.math.floorPowerOfTwo(u64, plan.block_count));
        }
    }

    /// Path of the current-generation pointer file for a base topic name.
    fn currentGenPath(self: *Bus, base: []const u8, buf: *[512]u8) ?[:0]u8 {
        return std.fmt.bufPrintZ(buf, "{s}/{s}.cur", .{ self.registry_dir, base }) catch null;
    }

    /// Publish the current generation name for same-host readers. The write
    /// is atomic (temp file + rename) so a reader never observes a partial
    /// name.
    fn writeCurrentGeneration(self: *Bus, entry: *Entry) void {
        _ = self.publishCurrentName(entry.base_ipc_name, entry.ipc_name);
    }

    fn publishCurrentName(self: *Bus, base: []const u8, name: []const u8) bool {
        var path_buf: [512]u8 = undefined;
        const path = self.currentGenPath(base, &path_buf) orelse return false;
        var temp_buf: [512]u8 = undefined;
        const temp = std.fmt.bufPrintZ(&temp_buf, "{s}/.cur-{d}-{x}", .{
            self.registry_dir,
            std.os.linux.getpid(),
            ipc.platform.randomU32(),
        }) catch return false;
        const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
        const fd = std.c.open(temp.ptr, flags, @as(c_uint, 0o600));
        if (fd < 0) return false;
        var offset: usize = 0;
        while (offset < name.len) {
            const written = std.c.write(fd, name[offset..].ptr, name.len - offset);
            if (written <= 0) {
                _ = std.c.close(fd);
                _ = std.c.unlink(temp.ptr);
                return false;
            }
            offset += @intCast(written);
        }
        _ = std.c.close(fd);
        if (std.c.rename(temp.ptr, path.ptr) != 0) {
            _ = std.c.unlink(temp.ptr);
            return false;
        }
        return true;
    }

    /// Read the current generation name for a base topic name. Returns a
    /// slice into `buf`.
    fn readCurrentGeneration(self: *Bus, base: []const u8, buf: []u8) ?[]const u8 {
        var path_buf: [512]u8 = undefined;
        const path = self.currentGenPath(base, &path_buf) orelse return null;
        const flags: std.c.O = .{ .ACCMODE = .RDONLY };
        const fd = std.c.open(path.ptr, flags, @as(c_uint, 0));
        if (fd < 0) return null;
        defer _ = std.c.close(fd);
        const n = std.c.read(fd, buf.ptr, buf.len);
        if (n <= 0) return null;
        return std.mem.trimEnd(u8, buf[0..@intCast(n)], "\n");
    }

    fn generationFromName(base: []const u8, name: []const u8) u32 {
        if (name.len <= base.len + 2) return 0;
        if (!std.mem.startsWith(u8, name, base)) return 0;
        if (name[base.len] != '_' or name[base.len + 1] != 'g') return 0;
        return std.fmt.parseInt(u32, name[base.len + 2 ..], 10) catch 0;
    }

    fn ensureEntry(
        self: *Bus,
        topic_name: []const u8,
        type_name: []const u8,
        qos: ipc.core.qos.Qos,
        max_payload: u32,
    ) !*Entry {
        self.lock();
        defer self.mutex.unlock();
        self.pruneRetiredLocked();
        if (self.entries.get(topic_name)) |entry| {
            if (!std.mem.eql(u8, entry.type_name, type_name)) return error.TypeMismatch;
            return entry;
        }

        const hash = std.hash.Wyhash.hash(0, topic_name) ^ std.hash.Wyhash.hash(0, type_name);
        const base_name = try std.fmt.allocPrint(self.allocator, "ddsz_{d}_{x}", .{ self.domain_id, hash });
        defer self.allocator.free(base_name);

        // Prefer the writer's advertised type size. Dynamic/raw writers leave
        // it at zero, so fall back to the participant's payload budget.
        const payload_hint: u32 = if (max_payload != 0) max_payload else self.default_max_payload;
        const plan = try self.planTopic(qos, payload_hint, null);

        // Follow the newest generation if a writer already grew this topic.
        var opened: ?discovery.fs_registry.OpenResult = null;
        var current_copy: ?[]u8 = null;
        defer if (current_copy) |copy| self.allocator.free(copy);
        {
            var cur_buf: [128]u8 = undefined;
            if (self.readCurrentGeneration(base_name, &cur_buf)) |current| {
                if (!std.mem.eql(u8, current, base_name)) {
                    const current_topic = self.registry.openBounded(current, @min(self.block_budget, self.budget.available())) catch |err| switch (err) {
                        error.SegmentTooLarge => return error.LocalIpcUnavailable,
                        else => null,
                    };
                    if (current_topic) |topic| {
                        if (self.allocator.dupe(u8, current)) |copy| {
                            opened = .{ .topic = topic, .created = false };
                            current_copy = copy;
                        } else |_| {
                            topic.deinit();
                            return error.OutOfMemory;
                        }
                    }
                }
            }
        }
        if (opened == null) {
            opened = self.registry.createOrOpen(base_name, .{
                .name = base_name,
                .block_size = plan.block_size,
                .max_mapping_bytes = @min(self.block_budget, self.budget.available()),
                .block_count = plan.block_count,
                .ring_capacity = plan.ring_capacity,
                .qos = plan.qos,
                .spsc = plan.spsc,
                .max_subscribers = plan.max_subscribers,
                .subscriber_overflow = plan.subscriber_overflow,
                // Align the payload area to a cache line; the DDS envelope header
                // is a full line, so user payloads start line-aligned.
                .payload_alignment = ipc.abi.cache_line_bytes,
                // The bus keeps its own counters; skip per-loan statistics atomics.
                .track_stats = false,
            }) catch return error.LocalIpcUnavailable;
        }
        const opened_result = opened.?;
        errdefer opened_result.topic.deinit();
        const actual_name = current_copy orelse base_name;

        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        const lease = try GenerationLease.create(self.allocator, opened_result.topic);
        errdefer self.allocator.destroy(lease);
        const key = try self.allocator.dupe(u8, topic_name);
        errdefer self.allocator.free(key);
        const type_copy = try self.allocator.dupe(u8, type_name);
        errdefer self.allocator.free(type_copy);
        const ipc_name_copy = try self.allocator.dupe(u8, actual_name);
        errdefer self.allocator.free(ipc_name_copy);
        const base_copy = try self.allocator.dupe(u8, base_name);
        errdefer self.allocator.free(base_copy);
        entry.* = .{
            .topic = opened_result.topic,
            .lease = lease,
            .type_name = type_copy,
            .ipc_name = ipc_name_copy,
            .base_ipc_name = base_copy,
            .qos = qos,
            .payload_hint = payload_hint,
            .generation = generationFromName(base_name, actual_name),
        };
        try self.budget.charge(entry.topic.segment.mappedSize());
        errdefer self.budget.release(entry.topic.segment.mappedSize());
        try self.entries.put(self.allocator, key, entry);
        if (self.grow) self.writeCurrentGeneration(entry);
        return entry;
    }

    /// Create a new generation of the topic's segment with a block size large
    /// enough for `needed` payload bytes, migrate the local readers and
    /// advertise the new name through the registry. The bus lock must be
    /// held. The old generation is retired (kept mapped) so in-flight loans
    /// from it remain valid. Growth is limited to single-writer topics: lean
    /// topics enforce that, and a multi-writer fan-out topic would leave the
    /// other writers publishing into the old generation.
    fn growTopicLocked(self: *Bus, entry: *Entry, needed: usize, _: *LocalWriter) !void {
        if (!self.grow) return error.GrowDisabled;
        self.pruneRetiredLocked();
        if (entry.degraded) return error.Degraded;
        if (!self.lean and entry.writer_count > 1) return error.MultipleWriters;
        // Capture reader wake targets before the old generation is unlinked.
        self.refreshWakeTargetsLocked(entry);
        var block_size: u64 = 4096;
        const minimum = std.math.add(u64, @intCast(needed), ipc.abi.block_header_bytes) catch return error.PayloadTooLarge;
        while (block_size < minimum) {
            block_size <<= 1;
            if (block_size > ipc.abi.max_block_size) return error.PayloadTooLarge;
        }
        var generation = std.math.add(u32, entry.generation, 1) catch return error.GenerationExhausted;
        var opened: discovery.fs_registry.OpenResult = undefined;
        var name_buf: [128]u8 = undefined;
        var selected_name: []const u8 = undefined;
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            if (attempt > 8) return error.CreateFailed;
            const name = try std.fmt.bufPrint(&name_buf, "{s}_g{d}", .{ entry.base_ipc_name, generation });
            const plan = try self.planTopic(entry.qos, entry.payload_hint, block_size);
            const result = self.registry.createOrOpen(name, .{
                .name = name,
                .block_size = plan.block_size,
                .max_mapping_bytes = @min(self.block_budget, self.budget.available()),
                .block_count = plan.block_count,
                .ring_capacity = plan.ring_capacity,
                .qos = plan.qos,
                .spsc = plan.spsc,
                .max_subscribers = plan.max_subscribers,
                .subscriber_overflow = plan.subscriber_overflow,
                .payload_alignment = ipc.abi.cache_line_bytes,
                .track_stats = false,
            }) catch return error.LocalIpcUnavailable;
            if (result.topic.arena.payloadCapacity() >= needed) {
                opened = result;
                selected_name = name;
                break;
            }
            // A concurrent grower created this generation for a smaller
            // sample; try the next one.
            result.topic.deinit();
            if (result.created) _ = self.registry.remove(name);
            generation = std.math.add(u32, generation, 1) catch return error.GenerationExhausted;
        }
        var keep = false;
        defer if (!keep) {
            opened.topic.deinit();
            if (opened.created) _ = self.registry.remove(selected_name);
        };
        try self.budget.charge(opened.topic.segment.mappedSize());
        errdefer self.budget.release(opened.topic.segment.mappedSize());
        try self.installTopicLocked(entry, opened.topic, selected_name, generation, false, true);
        keep = true;
    }

    fn installTopicLocked(self: *Bus, entry: *Entry, topic: *ipc.shm.topic.Topic, name: []const u8, generation: u32, restore: bool, publish_name: bool) !void {
        var prepared = try replacement.Prepared.init(self.allocator, entry, topic, name, restore);
        defer prepared.deinit();
        if (publish_name and !self.publishCurrentName(entry.base_ipc_name, name)) return error.PublishGenerationFailed;
        const previous_name = entry.ipc_name;
        const previous_topic = entry.topic;
        if (entry.reader_slots.items.len != 0) self.removeReaderRegistration(entry);
        prepared.commit(entry, generation);
        if (restore) {
            previous_topic.markStale();
            entry.degraded = false;
        }
        if (publish_name) _ = self.registry.remove(previous_name);
        self.allocator.free(previous_name);
        entry.last_gen_check_ns = 0;
        entry.follow_generation_notice = false;
        for (entry.writers.items) |writer| {
            writer.ipc_segment_id = entry.topic.segmentId();
            writer.ipc_segment_generation = entry.topic.header.generation;
            writer.requestIpcAnnouncement();
        }
        if (entry.reader_slots.items.len != 0) self.writeReaderRegistration(entry);
        self.notifyGenerationReaders(entry);
        self.pruneRetiredLocked();
    }

    fn recoverEntryLocked(self: *Bus, entry: *Entry) !void {
        if (!entry.degraded and entry.topic.header.flags & ipc.abi.Flags.stale == 0) return;
        if (entry.writer_count == 0 and entry.readers.items.len == 0) return;
        if (self.lean and (entry.writer_count > 1 or entry.readers.items.len > 1)) return error.UnsupportedTopology;
        if (entry.topic.stats().queued != 0) return error.QueuedDataPending;
        self.pruneRetiredLocked();
        self.refreshWakeTargetsLocked(entry);
        const current = entry.topic;
        var generation = entry.generation;
        for (0..9) |_| {
            generation = std.math.add(u32, generation, 1) catch return error.GenerationExhausted;
            const name = try std.fmt.allocPrint(self.allocator, "{s}_g{d}", .{ entry.base_ipc_name, generation });
            defer self.allocator.free(name);
            const opened = try self.registry.createOrOpen(name, .{
                .name = name,
                .max_mapping_bytes = @min(self.block_budget, self.budget.available()),
                .block_size = current.header.block_size,
                .block_count = current.header.block_count,
                .ring_capacity = current.header.ring_capacity,
                .qos = current.qos,
                .spsc = current.ring.spsc,
                .max_subscribers = current.max_subscribers,
                .subscriber_overflow = current.subscriber_overflow,
                .payload_alignment = current.header.payload_alignment,
                .user_header_bytes = current.header.user_header_bytes,
                .history_depth = current.history_depth,
                .track_stats = false,
            });
            var keep = false;
            defer if (!keep) {
                opened.topic.deinit();
                if (opened.created) _ = self.registry.remove(name);
            };
            if (!opened.created or opened.topic.segment.isStale() or opened.topic.stats().queued != 0) continue;
            try self.budget.charge(opened.topic.segment.mappedSize());
            defer if (!keep) self.budget.release(opened.topic.segment.mappedSize());
            try self.installTopicLocked(entry, opened.topic, name, generation, true, true);
            keep = true;
            return;
        }
        return error.CreateFailed;
    }

    fn entryForReader(self: *Bus, reader: *LocalReader) ?*Entry {
        if (reader.bus_slot_entry) |cached| {
            const entry: *Entry = @ptrCast(@alignCast(cached));
            if (reader.bus_slot_index < entry.reader_slots.items.len and
                entry.reader_slots.items[reader.bus_slot_index].reader == reader) return entry;
        }
        return self.entries.get(reader.topic_name);
    }

    /// Reader side of dynamic growth: if another process grew the topic,
    /// attach the newest generation and move this reader's subscriptions.
    /// The bus lock must be held and the check is time-throttled.
    fn maybeMigrateLocked(self: *Bus, entry: *Entry) void {
        const stale = entry.topic.header.flags & ipc.abi.Flags.stale != 0;
        if (!self.grow and !entry.degraded and !stale and !entry.follow_generation_notice) return;
        const now = types.monotonicNanos();
        if (entry.last_gen_check_ns != 0 and now - entry.last_gen_check_ns < gen_check_interval_ns) return;
        entry.last_gen_check_ns = now;
        var cur_buf: [128]u8 = undefined;
        const current = self.readCurrentGeneration(entry.base_ipc_name, &cur_buf) orelse return;
        if (std.mem.eql(u8, current, entry.ipc_name)) {
            entry.follow_generation_notice = false;
            return;
        }
        const generation = generationFromName(entry.base_ipc_name, current);
        if (generation <= entry.generation) return;
        // Finish delivery from each local old subscription before detaching
        // it. Taken views may remain alive through their canonical lease.
        if (entry.topic.direct and entry.reader_slots.items.len != 0 and entry.topic.stats().queued != 0) return;
        if (!entry.topic.direct) for (entry.reader_slots.items) |slot| {
            if (slot.subscriber.ring.len() != 0) return;
        };
        self.pruneRetiredLocked();
        const maybe_topic = self.registry.openBounded(current, @min(self.block_budget, self.budget.available())) catch return;
        const topic = maybe_topic orelse return;
        var keep = false;
        defer if (!keep) topic.deinit();
        self.budget.charge(topic.segment.mappedSize()) catch return;
        defer if (!keep) self.budget.release(topic.segment.mappedSize());
        const restore = entry.degraded and (!self.lean or (entry.writer_count <= 1 and entry.readers.items.len <= 1));
        self.installTopicLocked(entry, topic, current, generation, restore, false) catch return;
        keep = true;
    }

    fn entryFor(self: *Bus, writer: *LocalWriter) ?*Entry {
        const cached = writer.bus_entry orelse return null;
        const entry: *Entry = @ptrCast(@alignCast(cached));
        if (entry.degraded or entry.topic.header.flags & ipc.abi.Flags.stale != 0) {
            entry.last_gen_check_ns = 0;
            self.maybeMigrateLocked(entry);
            self.recoverEntryLocked(entry) catch {};
        }
        if (entry.degraded or !std.mem.eql(u8, entry.type_name, writer.type_name)) return null;
        if (entry.topic.fanout and entry.topic.header.subscriber_count.load(.acquire) == 0) return null;
        return entry;
    }

    fn publishEntry(
        self: *Bus,
        target: *Entry,
        writer: *LocalWriter,
        payload: []const u8,
        sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) bool {
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            var publisher = target.topic.publisher();
            var loan = publisher.loan() catch return false;
            // Direct topics with no inline QoS carry the envelope in the
            // block header's scratch fields; the payload starts at the
            // payload area. This keeps the take to the header line and the
            // payload line instead of a separate payload-area envelope line.
            if (target.topic.direct and inline_qos.len == 0) {
                const block = loan.block orelse {
                    publisher.cancel(&loan);
                    return false;
                };
                if (payload.len > loan.capacity()) {
                    publisher.cancel(&loan);
                    if (attempt != 0 or !self.grow) return false;
                    self.growTopicLocked(target, payload.len, writer) catch return false;
                    continue;
                }
                writeLeanHeader(block, writer.guid, sn, timestamp);
                @memcpy(loan.payload[0..payload.len], payload);
                loan.setLength(payload.len) catch {
                    publisher.cancel(&loan);
                    return false;
                };
                _ = publisher.publish(&loan) catch {
                    publisher.cancel(&loan);
                    return false;
                };
                self.published += 1;
                return true;
            }
            const total = header_len + inline_qos.len + payload.len;
            if (total > loan.capacity()) {
                publisher.cancel(&loan);
                if (attempt != 0 or !self.grow) return false;
                self.growTopicLocked(target, total, writer) catch return false;
                continue;
            }
            writeHeader(loan.payload[0..header_len], writer.guid, sn, timestamp, inline_qos.len, payload.len);
            @memcpy(loan.payload[header_len .. header_len + inline_qos.len], inline_qos);
            @memcpy(loan.payload[header_len + inline_qos.len .. total], payload);
            loan.setLength(total) catch {
                publisher.cancel(&loan);
                return false;
            };
            if (target.topic.direct) stampLegacyLayout(loan.block);
            _ = publisher.publish(&loan) catch {
                publisher.cancel(&loan);
                return false;
            };
            self.published += 1;
            return true;
        }
    }

    /// Publish one sample to local readers. Returns false when no local topic
    /// exists, the payload does not fit, or the IPC queue is full; the caller
    /// then keeps the UDP/TCP path.
    pub fn publish(
        self: *Bus,
        writer: *LocalWriter,
        payload: []const u8,
        sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) bool {
        self.lock();
        defer self.mutex.unlock();
        const target = self.entryFor(writer) orelse return false;
        const published = self.publishEntry(target, writer, payload, sn, timestamp, inline_qos);
        if (published) self.notifyEntryReaders(target);
        return published;
    }

    /// Lock-free publish for a single-threaded participant (no reactor or
    /// wake thread). Refuses degraded or stale topics so the caller falls
    /// back to the locked path, which owns migration and recovery.
    pub fn publishUnlocked(
        self: *Bus,
        writer: *LocalWriter,
        payload: []const u8,
        sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) bool {
        const cached = writer.bus_entry orelse return false;
        const target: *Entry = @ptrCast(@alignCast(cached));
        if (target.degraded or target.topic.header.flags & ipc.abi.Flags.stale != 0) return false;
        if (target.topic.fanout and target.topic.header.subscriber_count.load(.acquire) == 0) return false;
        const published = self.publishEntry(target, writer, payload, sn, timestamp, inline_qos);
        if (published) self.notifyEntryReaders(target);
        return published;
    }

    /// A prepared zero-copy sample: the caller writes the payload at
    /// `payload`, then `publishLoan` fills the envelope header and publishes
    /// the block without copying the payload again.
    pub const Loan = struct {
        publisher: ipc.shm.topic.Publisher,
        sample: ipc.shm.topic.Loan,
        entry: *Entry,
        /// Inline QoS bytes already copied into the block (envelope area).
        inline_qos: []u8,
        /// Caller-writable payload area inside the block.
        payload: []u8,
        generation_lease: *GenerationLease,
        generation_held: bool = true,

        fn unpin(self: *Loan) void {
            if (!self.generation_held) return;
            self.generation_held = false;
            self.generation_lease.release();
        }
    };

    /// Loan a shared block for `max_payload` bytes (0 requests the whole
    /// block). Returns null when there is no local topic, the sample does not
    /// fit, or no block is free; the caller then uses the heap fallback.
    pub fn beginLoan(self: *Bus, writer: *LocalWriter, inline_qos: []const u8, max_payload: usize) ?Loan {
        self.lock();
        defer self.mutex.unlock();
        const target = self.entryFor(writer) orelse return null;
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            var publisher = target.topic.publisher();
            var sample = publisher.loan() catch blk: {
                const waiting_topic = publisher.topic;
                if (!waiting_topic.direct) return null;
                // Keep this mapping stable while allowing a consumer on the
                // same bus to take/release the single block during the wait.
                const waiting_lease = target.lease;
                if (!waiting_lease.acquire()) return null;
                self.mutex.unlock();
                const deadline = types.monotonicNanos() + 200_000;
                var retry_sample: ?ipc.shm.topic.Loan = null;
                var spins: u32 = 0;
                while (true) {
                    spins +%= 1;
                    if ((spins & 0x3FF) == 0 and types.monotonicNanos() >= deadline) break;
                    std.atomic.spinLoopHint();
                    retry_sample = publisher.loan() catch continue;
                    break;
                }
                self.lock();
                defer waiting_lease.release();
                if (waiting_topic != target.topic or target.degraded) {
                    if (retry_sample) |*pending| publisher.cancel(pending);
                    return null;
                }
                break :blk retry_sample orelse return null;
            };
            // Direct topics with no inline QoS use the lean header-in-block
            // envelope: the payload starts at the payload area, so the reader
            // only touches the block header line and the payload line.
            const lean = target.topic.direct and inline_qos.len == 0;
            const prefix: usize = if (lean) 0 else header_len + inline_qos.len;
            const available = sample.capacity() -| prefix;
            const want = if (max_payload == 0) available else max_payload;
            if (prefix > sample.capacity() or want > available) {
                publisher.cancel(&sample);
                if (attempt != 0 or !self.grow) return null;
                const needed = std.math.add(usize, prefix, want) catch return null;
                self.growTopicLocked(target, needed, writer) catch return null;
                continue;
            }
            const inline_copy = sample.payload[header_len .. header_len + inline_qos.len];
            if (inline_qos.len != 0) @memcpy(inline_copy, inline_qos);
            if (!target.lease.acquire()) {
                publisher.cancel(&sample);
                return null;
            }
            return .{
                .publisher = publisher,
                .sample = sample,
                .entry = target,
                .inline_qos = inline_copy,
                .payload = sample.payload[prefix..][0..want],
                .generation_lease = target.lease,
            };
        }
    }

    /// True when the writer's cached local topic can serve a lock-free loan:
    /// the mapping exists, is not degraded or stale, and (for fan-out) still
    /// has a subscriber. Migration and recovery stay on the locked path.
    pub fn entryUsable(self: *Bus, writer: *LocalWriter) bool {
        _ = self;
        const cached = writer.bus_entry orelse return false;
        const entry: *Entry = @ptrCast(@alignCast(cached));
        if (entry.degraded or entry.topic.header.flags & ipc.abi.Flags.stale != 0) return false;
        if (entry.topic.fanout and entry.topic.header.subscriber_count.load(.acquire) == 0) return false;
        return std.mem.eql(u8, entry.type_name, writer.type_name);
    }

    /// Lock-free loan creation for a single-threaded participant (no reactor
    /// or wake thread) on a topic that cannot grow. The caller checks
    /// `entryUsable` first. A null result is final for this attempt: recovery
    /// and migration belong to the locked `beginLoan`, which the caller
    /// reaches on the next attempt once the cached mapping turns stale, so
    /// generation exhaustion keeps its documented retry sequence.
    pub fn beginLoanUnlocked(self: *Bus, writer: *LocalWriter, inline_qos: []const u8, max_payload: usize) ?Loan {
        if (self.grow) return null;
        const cached = writer.bus_entry orelse return null;
        const target: *Entry = @ptrCast(@alignCast(cached));
        if (target.degraded or target.topic.header.flags & ipc.abi.Flags.stale != 0) return null;
        if (target.topic.fanout and target.topic.header.subscriber_count.load(.acquire) == 0) return null;
        var publisher = target.topic.publisher();
        var sample = publisher.loan() catch |err| switch (err) {
            // `allocDirect` already marked the segment stale; the next
            // attempt observes that and recovers through the locked path.
            error.GenerationExhausted => return null,
            error.Exhausted => blk: {
                if (!target.topic.direct) return null;
                // The single block is owned by the consumer; poll until it
                // is released, mirroring the locked wait.
                const deadline = types.monotonicNanos() + 200_000;
                var spins: u32 = 0;
                while (true) {
                    spins +%= 1;
                    if ((spins & 0x3FF) == 0 and types.monotonicNanos() >= deadline) return null;
                    std.atomic.spinLoopHint();
                    break :blk publisher.loan() catch continue;
                }
            },
            else => return null,
        };
        // Direct topics with no inline QoS use the lean header-in-block
        // envelope, exactly like the locked path.
        const lean = target.topic.direct and inline_qos.len == 0;
        const prefix: usize = if (lean) 0 else header_len + inline_qos.len;
        const available = sample.capacity() -| prefix;
        const want = if (max_payload == 0) available else max_payload;
        if (prefix > sample.capacity() or want > available) {
            publisher.cancel(&sample);
            return null;
        }
        const inline_copy = sample.payload[header_len .. header_len + inline_qos.len];
        if (inline_qos.len != 0) @memcpy(inline_copy, inline_qos);
        if (!target.lease.acquire()) {
            publisher.cancel(&sample);
            return null;
        }
        return .{
            .publisher = publisher,
            .sample = sample,
            .entry = target,
            .inline_qos = inline_copy,
            .payload = sample.payload[prefix..][0..want],
            .generation_lease = target.lease,
        };
    }

    /// Publish a loaned block. Returns false when the block could not be
    /// published; the loan stays valid so the caller can still send the
    /// payload over RTPS and then cancel it.
    pub fn publishLoan(
        self: *Bus,
        loan: *Loan,
        writer: *LocalWriter,
        payload_len: usize,
        sn: types.SequenceNumber,
        timestamp: types.Timestamp,
    ) bool {
        if (payload_len > loan.payload.len) return false;
        self.lock();
        defer self.mutex.unlock();
        // The native loan owns its original topic. A migrated entry must not
        // choose its envelope layout or claim delivery through a new route.
        const topic = loan.sample.topic;
        if (topic != loan.entry.topic or loan.entry.degraded) return false;
        if (topic.direct and loan.inline_qos.len == 0) {
            const block = loan.sample.block orelse return false;
            writeLeanHeader(block, writer.guid, sn, timestamp);
            loan.sample.setLength(payload_len) catch return false;
            _ = loan.publisher.publish(&loan.sample) catch return false;
        } else {
            writeHeader(loan.sample.payload[0..header_len], writer.guid, sn, timestamp, loan.inline_qos.len, payload_len);
            const total = header_len + loan.inline_qos.len + payload_len;
            loan.sample.setLength(total) catch return false;
            if (topic.direct) stampLegacyLayout(loan.sample.block);
            _ = loan.publisher.publish(&loan.sample) catch return false;
        }
        self.published += 1;
        self.loans_published += 1;
        loan.unpin();
        self.notifyEntryReaders(loan.entry);
        return true;
    }

    pub fn cancelLoan(self: *Bus, loan: *Loan) void {
        self.lock();
        defer self.mutex.unlock();
        loan.publisher.cancel(&loan.sample);
        loan.unpin();
    }

    /// Lock-free loan publication for a single-threaded participant. The loan
    /// was created by `beginLoanUnlocked`; a migrated entry rejects it so the
    /// caller can retry through the locked path.
    pub fn publishLoanUnlocked(self: *Bus, loan: *Loan, writer: *LocalWriter, payload_len: usize, sn: types.SequenceNumber, timestamp: types.Timestamp) bool {
        if (payload_len > loan.payload.len) return false;
        const topic = loan.sample.topic;
        if (topic != loan.entry.topic or loan.entry.degraded) return false;
        if (topic.direct and loan.inline_qos.len == 0) {
            const block = loan.sample.block orelse return false;
            writeLeanHeader(block, writer.guid, sn, timestamp);
            loan.sample.setLength(payload_len) catch return false;
            _ = loan.publisher.publish(&loan.sample) catch return false;
        } else {
            writeHeader(loan.sample.payload[0..header_len], writer.guid, sn, timestamp, loan.inline_qos.len, payload_len);
            const total = header_len + loan.inline_qos.len + payload_len;
            loan.sample.setLength(total) catch return false;
            if (topic.direct) stampLegacyLayout(loan.sample.block);
            _ = loan.publisher.publish(&loan.sample) catch return false;
        }
        self.published += 1;
        self.loans_published += 1;
        loan.unpin();
        self.notifyEntryReaders(loan.entry);
        return true;
    }

    /// Publish a contiguous sequence number range. Returns the number of
    /// samples accepted; the caller only skips the UDP path for local readers
    /// when every sample made it into shared memory. Samples are packed into
    /// batch envelopes so one loan/ring push/wakeup covers many samples; a
    /// short batch falls back to RTPS and the reliable ACKNACK path repairs
    /// any gap.
    pub fn publishBatch(
        self: *Bus,
        writer: *LocalWriter,
        payloads: []const []const u8,
        first_sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) usize {
        return self.publishBatchWithRoute(writer, payloads, first_sn, timestamp, inline_qos).accepted;
    }

    pub const BatchRoute = struct { accepted: usize, has_route: bool };

    pub fn publishBatchWithRoute(
        self: *Bus,
        writer: *LocalWriter,
        payloads: []const []const u8,
        first_sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) BatchRoute {
        if (payloads.len == 0) return .{ .accepted = 0, .has_route = false };
        self.lock();
        defer self.mutex.unlock();
        const target = self.entryFor(writer) orelse return .{ .accepted = 0, .has_route = false };
        var published: usize = 0;
        while (published < payloads.len) {
            const capacity = target.topic.arena.payloadCapacity();
            const chunk = fitBatchChunk(payloads[published..], inline_qos.len, capacity);
            if (chunk == 0) {
                if (!self.grow) break;
                var wanted: usize = batch_header_len + inline_qos.len;
                if (wanted > ipc.abi.max_block_size - ipc.abi.block_header_bytes) break;
                const limit = @min(payloads.len - published, 64);
                for (payloads[published..][0..limit]) |payload| {
                    const add = std.math.add(usize, payload.len, 4) catch break;
                    if (add > ipc.abi.max_block_size - ipc.abi.block_header_bytes - wanted) break;
                    wanted += add;
                }
                if (wanted == batch_header_len + inline_qos.len) break;
                const growth = self.growTopicLocked(target, wanted, writer);
                growth catch break;
                continue;
            }
            const chunk_sn = types.SequenceNumber.fromI64(first_sn.toI64() + @as(i64, @intCast(published)));
            if (!self.publishBatchChunk(target, writer, payloads[published .. published + chunk], chunk_sn, timestamp, inline_qos)) break;
            published += chunk;
        }
        if (published != 0) self.notifyEntryReaders(target);
        return .{ .accepted = published, .has_route = true };
    }

    fn publishBatchChunk(
        self: *Bus,
        target: *Entry,
        writer: *LocalWriter,
        payloads: []const []const u8,
        first_sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) bool {
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            var publisher = target.topic.publisher();
            var loan = publisher.loan() catch return false;
            const total = batch_header_len + inline_qos.len + batchRecordsSize(payloads);
            if (total > loan.capacity()) {
                publisher.cancel(&loan);
                if (attempt != 0 or !self.grow) return false;
                self.growTopicLocked(target, total, writer) catch return false;
                continue;
            }
            writeBatchHeader(loan.payload[0..batch_header_len], writer.guid, first_sn, timestamp, payloads.len, inline_qos.len);
            @memcpy(loan.payload[batch_header_len .. batch_header_len + inline_qos.len], inline_qos);
            var offset = batch_header_len + inline_qos.len;
            for (payloads) |payload| {
                writeU32(loan.payload, offset, @intCast(payload.len));
                offset += 4;
                @memcpy(loan.payload[offset .. offset + payload.len], payload);
                offset += payload.len;
            }
            loan.setLength(offset) catch {
                publisher.cancel(&loan);
                return false;
            };
            if (target.topic.direct) stampLegacyLayout(loan.block);
            _ = publisher.publish(&loan) catch {
                publisher.cancel(&loan);
                return false;
            };
            self.published += payloads.len;
            return true;
        }
    }

    /// Drain local IPC topics into their readers. Called from `Participant.step`
    /// and from the wake thread; returns true when at least one sample was
    /// delivered so the caller can wake the reactor for callbacks.
    pub fn poll(self: *Bus) bool {
        return self.pollExcept(0);
    }

    /// Yield the application reader's subscription while draining other
    /// subscriptions and processing generation notices.
    pub fn pollExcept(self: *Bus, application_reader: usize) bool {
        var acks: [32]AckTarget = undefined;
        var ack_count: usize = 0;
        var delivered = false;

        self.lock();
        const changed = self.acceptGenerationNoticeLocked();
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |entry_ptr| {
            const entry = entry_ptr.*;
            if (changed) self.maybeMigrateLocked(entry);
            var entry_delivered = false;
            for (entry.reader_slots.items) |*slot| {
                if (@intFromPtr(slot.reader) == application_reader) continue;
                if (self.drainSlotLocked(slot, &acks, &ack_count)) entry_delivered = true;
            }
            delivered = delivered or entry_delivered;
            if (!entry_delivered) self.maybeMigrateLocked(entry);
        }
        self.mutex.unlock();

        self.flushAcks(acks[0..ack_count]);
        return delivered;
    }

    /// Drain only `reader`'s subscription into its queue. Application threads
    /// that poll a reader directly use this to receive local samples without
    /// waiting for the bus wake thread, mirroring `app_thread_data_poll` for
    /// UDP user data. The bus lock is taken before the reader's enqueue
    /// (which takes the participant mutex), the same order as `poll`.
    ///
    /// The application thread never waits for the lock: if the wake thread or
    /// reactor holds it, that thread is already draining and will enqueue the
    /// sample, so skipping avoids priority inversion on a loaded host.
    pub fn pollReader(self: *Bus, reader: *LocalReader) ReaderPoll {
        if (!self.mutex.tryLock()) return .empty;
        if (self.acceptGenerationNoticeLocked()) {
            if (self.entryForReader(reader)) |entry| self.maybeMigrateLocked(entry);
        }
        var acks: [32]AckTarget = undefined;
        var ack_count: usize = 0;
        var delivered = false;
        var has_slot = false;

        if (self.findReaderSlot(reader)) |slot| {
            has_slot = true;
            if (self.drainSlotLocked(slot, &acks, &ack_count)) delivered = true;
        }
        if (!delivered) {
            if (self.entryForReader(reader)) |entry| self.maybeMigrateLocked(entry);
        }
        self.mutex.unlock();

        self.flushAcks(acks[0..ack_count]);
        if (delivered) return .delivered;
        return if (has_slot) .empty else .no_subscription;
    }

    /// Resolve the reader's slot, preferring the cached entry/index. The
    /// cached slot is validated before use; a stale index (slot removal swaps
    /// the last entry) falls back to the topic-name lookup.
    fn findReaderSlot(self: *Bus, reader: *LocalReader) ?*ReaderSlot {
        if (reader.bus_slot_entry) |cached| {
            const entry: *Entry = @ptrCast(@alignCast(cached));
            if (reader.bus_slot_index < entry.reader_slots.items.len) {
                const slot = &entry.reader_slots.items[reader.bus_slot_index];
                if (slot.reader == reader) return slot;
            }
        }
        const entry = self.entries.get(reader.topic_name) orelse return null;
        for (entry.reader_slots.items, 0..) |*slot, index| {
            if (slot.reader != reader) continue;
            reader.bus_slot_entry = entry;
            reader.bus_slot_index = @intCast(index);
            return slot;
        }
        return null;
    }

    /// Parse one single-sample envelope (see `parseEnvelopeImpl`).
    pub fn parseEnvelope(_: *Bus, sample: *const ipc.shm.topic.Received) ?ParsedEnvelope {
        return parseEnvelopeImpl(sample);
    }

    /// A bound reader slot for the application-thread direct take. The bus
    /// lock stays held until `endDirect`.
    pub const DirectSlot = struct { slot: *ReaderSlot };

    /// Bind the reader's local subscription without waiting for the bus lock.
    /// Returns null when the bus is busy or the reader has no subscription.
    pub fn beginDirect(self: *Bus, reader: *LocalReader) ?DirectSlot {
        if (!self.mutex.tryLock()) return null;
        if (self.acceptGenerationNoticeLocked()) {
            if (self.entryForReader(reader)) |entry| self.maybeMigrateLocked(entry);
        }
        if (self.findReaderSlot(reader)) |slot| return .{ .slot = slot };
        self.mutex.unlock();
        return null;
    }

    /// Release a direct slot.
    pub fn endDirect(self: *Bus) void {
        self.mutex.unlock();
    }

    /// One lock-free application-thread poll of the reader's local
    /// subscription.
    pub const LocalPoll = union(enum) {
        /// No usable local slot for this reader; use the bus/queue path.
        not_applicable,
        /// The local subscription has no published sample.
        empty,
        taken: ipc.shm.topic.Received,
    };

    /// Pop one sample from the reader's local subscription without the bus
    /// lock. Valid for a single-threaded participant: the slot is cached and
    /// never moves while this reader is registered, and both the direct
    /// block state and the shared ring are safe for one consumer. Idle polls
    /// only run the slot checks and one queue probe, so a spinning consumer
    /// keeps this path short.
    pub fn pollLocalUnlocked(self: *Bus, reader: *LocalReader) LocalPoll {
        // Growth may detach slots and unmap retired topics. Use beginDirect
        // or pollReader so taking and pinning a sample are serialized with it.
        if (self.grow or self.generationNoticePending()) return .not_applicable;
        const cached = reader.bus_slot_entry orelse return .not_applicable;
        const entry: *Entry = @ptrCast(@alignCast(cached));
        if (entry.degraded or entry.topic.header.flags & ipc.abi.Flags.stale != 0) return .not_applicable;
        const index = reader.bus_slot_index;
        if (index >= entry.reader_slots.items.len) return .not_applicable;
        const slot = &entry.reader_slots.items[index];
        if (slot.reader != reader) return .not_applicable;
        var sample = (slot.subscriber.take() catch null) orelse return .empty;
        if (sample.token == null and sample.direct_token == null) sample.pinMapping();
        return .{ .taken = sample };
    }

    /// Pop one sample from a bound slot. The caller holds the bus lock (via
    /// `beginDirect`) and the participant mutex, matching `poll`'s lock order.
    pub fn popDirect(self: *Bus, bound: DirectSlot) ?ipc.shm.topic.Received {
        var sample = (bound.slot.subscriber.take() catch null) orelse return null;
        if (self.grow or (sample.token == null and sample.direct_token == null)) sample.pinMapping();
        return sample;
    }

    /// Drain one registered reader slot. The bus lock must be held.
    fn drainSlotLocked(self: *Bus, slot: *ReaderSlot, acks: *[32]AckTarget, ack_count: *usize) bool {
        var delivered = false;
        var drained: usize = 0;
        while (drained < 256) : (drained += 1) {
            var sample = (slot.subscriber.take() catch break) orelse break;
            if (self.grow or (sample.token == null and sample.direct_token == null)) sample.pinMapping();
            delivered = self.deliverTakenLocked(slot.reader, &sample, acks, ack_count) or delivered;
        }
        return delivered;
    }

    pub fn enqueueTaken(self: *Bus, reader: *LocalReader, sample_in: ipc.shm.topic.Received) void {
        var sample = sample_in;
        var acks: [32]AckTarget = undefined;
        var ack_count: usize = 0;
        self.lock();
        _ = self.deliverTakenLocked(reader, &sample, &acks, &ack_count);
        self.mutex.unlock();
        self.flushAcks(acks[0..ack_count]);
    }

    fn deliverTakenLocked(self: *Bus, reader: *LocalReader, sample: *ipc.shm.topic.Received, acks: *[32]AckTarget, ack_count: *usize) bool {
        // The reader takes ownership of the block when a sample is
        // queued; only release it here when the envelope was
        // rejected before reaching the reader.
        var transferred = false;
        defer if (!transferred) sample.release();
        // A lean direct sample carries its envelope in the block header,
        // so its payload is user data and must not be scanned for the
        // batch magic.
        const lean = sample.topic.direct and sample.block != null and
            readU32(sample.block.?.metadataConst(), 0) == magic_lean;
        if (!lean) {
            if (sample.payload.len < 4) return false;
            if (readU32(sample.payload, 0) == magic_batch) {
                const batch = readBatchHeader(sample.payload) orelse return false;
                const result = self.deliverBatchLocked(reader, sample.payload, batch, sample);
                if (result.original_moved) transferred = true;
                recordWriterAcks(acks, ack_count, reader, batch.writer_guid);
                return result.delivered;
            }
        }
        const parsed = parseEnvelopeImpl(sample) orelse return false;
        const header = parsed.header;
        var queued: usize = 0;
        if (parsed.payload_len >= self.zero_copy_threshold) {
            const incoming = [_]LocalReader.LocalReceived{.{
                .sample = sample.*,
                .offset = parsed.payload_offset,
                .len = parsed.payload_len,
                .sn = header.sn,
                .writer_guid = header.writer_guid,
                .timestamp = header.timestamp,
                .related_identity = parsed.related_identity,
                .inline_qos = parsed.inline_qos,
            }};
            queued = reader.enqueueLocalReceivedBatch(&incoming);
            transferred = true;
        } else {
            const payload = sample.payload[parsed.payload_offset..][0..parsed.payload_len];
            const incoming = [_]reader_mod.LocalSample{.{
                .payload = payload,
                .sn = header.sn,
                .writer_guid = header.writer_guid,
                .timestamp = header.timestamp,
                .related_identity = parsed.related_identity,
                .inline_qos = parsed.inline_qos,
            }};
            queued = reader.enqueueLocalBatch(&incoming);
        }
        // A rejected or held sample still advances the writer receive
        // window and needs cumulative ACKs from every reliable reader.
        recordWriterAcks(acks, ack_count, reader, header.writer_guid);
        if (queued == 0) return false;
        self.received += queued;
        return true;
    }

    fn flushAcks(self: *Bus, acks: []AckTarget) void {
        _ = self;
        for (acks) |ack| {
            ack.reader.participant.ackLocalDelivery(ack.reader, ack.writer_guid);
        }
    }

    const BatchDelivery = struct {
        delivered: bool = false,
        /// The caller's `sample` reference was handed to the reader (directly
        /// or as the first record) and must not be released by the caller.
        original_moved: bool = false,
    };

    /// Split one batch envelope into zero-copy reader samples. Each record
    /// retains the shared block once, so the reader can hold the block until
    /// the application takes or drops the sample. Called with the bus lock
    /// held.
    fn deliverBatchLocked(
        self: *Bus,
        reader: *LocalReader,
        payload: []const u8,
        header: BatchHeader,
        sample: *ipc.shm.topic.Received,
    ) BatchDelivery {
        _ = payload;
        const queued = reader.participant.deliverLocalBatchReceived(sample.*, header, self.zero_copy_threshold);
        self.received += queued;
        return .{ .delivered = queued != 0, .original_moved = true };
    }
};

const AckTarget = struct { reader: *LocalReader, writer_guid: types.Guid };

fn recordWriterAcks(acks: []AckTarget, ack_count: *usize, reader: *LocalReader, writer_guid: types.Guid) void {
    if (!reader.qos.isReliable() and reader.reliable_matched.load(.monotonic) == 0) return;
    const participant = reader.participant;
    participant.mutex.lock();
    defer participant.mutex.unlock();
    for (participant.localDeliveryReadersLocked(writer_guid)) |matched| recordAck(acks, ack_count, matched, writer_guid);
}

fn recordAck(acks: []AckTarget, ack_count: *usize, reader: *LocalReader, writer_guid: types.Guid) void {
    if (!reader.qos.isReliable()) return;
    for (acks[0..ack_count.*]) |ack| {
        if (ack.reader == reader and ack.writer_guid.eql(writer_guid)) return;
    }
    if (ack_count.* < acks.len) {
        acks[ack_count.*] = .{ .reader = reader, .writer_guid = writer_guid };
        ack_count.* += 1;
    }
}

const Header = struct {
    writer_guid: types.Guid,
    sn: types.SequenceNumber,
    timestamp: types.Timestamp,
    inline_qos_len: u32,
    payload_len: u32,
};

fn writeU16(buffer: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, @ptrCast(buffer[offset..].ptr), value, .little);
}
fn writeU32(buffer: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, @ptrCast(buffer[offset..].ptr), value, .little);
}
fn writeI32(buffer: []u8, offset: usize, value: i32) void {
    std.mem.writeInt(i32, @ptrCast(buffer[offset..].ptr), value, .little);
}
fn readU16(buffer: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, @ptrCast(buffer[offset..].ptr), .little);
}
fn readU32(buffer: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, @ptrCast(buffer[offset..].ptr), .little);
}
fn readI32(buffer: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, @ptrCast(buffer[offset..].ptr), .little);
}

fn writeHeader(
    buffer: []u8,
    writer_guid: types.Guid,
    sn: types.SequenceNumber,
    timestamp: types.Timestamp,
    inline_len: usize,
    payload_len: usize,
) void {
    writeU32(buffer, 0, magic);
    writeU16(buffer, 4, version);
    writeU16(buffer, 6, 0);
    const guid = writer_guid.toBytes();
    @memcpy(buffer[8..24], &guid);
    writeI32(buffer, 24, sn.high);
    writeU32(buffer, 28, sn.low);
    writeI32(buffer, 32, timestamp.seconds);
    writeU32(buffer, 36, timestamp.fraction);
    writeU32(buffer, 40, @intCast(inline_len));
    writeU32(buffer, 44, @intCast(payload_len));
    // Reserved. This used to carry the writer pid, which cost a getpid
    // syscall on every publish and was never read.
    writeU32(buffer, 48, 0);
    writeU32(buffer, 52, 0);
}

fn readHeader(buffer: []const u8) ?Header {
    if (readU32(buffer, 0) != magic) return null;
    if (readU16(buffer, 4) != version) return null;
    var guid_bytes: [16]u8 = undefined;
    @memcpy(&guid_bytes, buffer[8..24]);
    return .{
        .writer_guid = types.Guid.fromBytes(guid_bytes),
        .sn = .{ .high = readI32(buffer, 24), .low = readU32(buffer, 28) },
        .timestamp = .{ .seconds = readI32(buffer, 32), .fraction = readU32(buffer, 36) },
        .inline_qos_len = readU32(buffer, 40),
        .payload_len = readU32(buffer, 44),
    };
}

/// Lean direct-topic envelope, stored in the block header scratch fields:
/// `metadata[0..32]` carries magic/version/guid/sn and `next_free` carries
/// the source timestamp. Direct blocks never use the free-list link or the
/// refcount, so both are free for the transport layer.
fn writeLeanHeader(block: *ipc.abi.BlockHeader, writer_guid: types.Guid, sn: types.SequenceNumber, timestamp: types.Timestamp) void {
    const meta = block.metadata();
    writeU32(meta, 0, magic_lean);
    writeU16(meta, 4, version);
    writeU16(meta, 6, 0);
    const guid = writer_guid.toBytes();
    @memcpy(meta[8..24], &guid);
    writeI32(meta, 24, sn.high);
    writeU32(meta, 28, sn.low);
    const ts_bits: u64 = (@as(u64, @as(u32, @bitCast(timestamp.seconds))) << 32) | @as(u64, timestamp.fraction);
    block.next_free.store(ts_bits, .monotonic);
}

const LeanHeader = struct {
    writer_guid: types.Guid,
    sn: types.SequenceNumber,
    timestamp: types.Timestamp,
};

fn readLeanHeader(block: *const ipc.abi.BlockHeader) ?LeanHeader {
    const meta = block.metadataConst();
    if (readU32(meta, 0) != magic_lean) return null;
    if (readU16(meta, 4) != version) return null;
    var guid_bytes: [16]u8 = undefined;
    @memcpy(&guid_bytes, meta[8..24]);
    const ts_bits = block.next_free.load(.monotonic);
    return .{
        .writer_guid = types.Guid.fromBytes(guid_bytes),
        .sn = .{ .high = readI32(meta, 24), .low = readU32(meta, 28) },
        .timestamp = .{
            .seconds = @bitCast(@as(u32, @truncate(ts_bits >> 32))),
            .fraction = @truncate(ts_bits),
        },
    };
}

/// Mark a direct-topic sample as using the payload-area envelope so a stale
/// lean marker in the header scratch is not mistaken for this sample's
/// layout.
fn stampLegacyLayout(block: ?*ipc.abi.BlockHeader) void {
    if (block) |b| writeU32(b.metadata(), 0, magic_legacy);
}

/// One parsed local-bus user-data envelope.
pub const ParsedEnvelope = struct {
    payload_offset: usize,
    payload_len: usize,
    header: Header,
    related_identity: ?types.SampleIdentity,
    inline_qos: []const u8 = &.{},
};

/// Parse a single-sample envelope. Returns null for batch envelopes and
/// malformed samples so the caller keeps them on the queue path.
fn parseEnvelopeImpl(sample: *const ipc.shm.topic.Received) ?ParsedEnvelope {
    // Direct topics may carry the lean envelope in the block header; the
    // payload then starts at the payload area and the take has already
    // fetched the header line for the state/length.
    if (sample.topic.direct) {
        if (sample.block) |block| {
            if (readU32(block.metadataConst(), 0) == magic_lean) {
                const header = readLeanHeader(block) orelse return null;
                return .{
                    .payload_offset = 0,
                    .payload_len = sample.payload.len,
                    .header = .{
                        .writer_guid = header.writer_guid,
                        .sn = header.sn,
                        .timestamp = header.timestamp,
                        .inline_qos_len = 0,
                        .payload_len = @intCast(sample.payload.len),
                    },
                    .related_identity = null,
                };
            }
        }
    }
    if (sample.payload.len < header_len) return null;
    if (readU32(sample.payload, 0) == magic_batch) return null;
    const header = readHeader(sample.payload[0..header_len]) orelse return null;
    const inline_len: usize = header.inline_qos_len;
    const payload_len: usize = header.payload_len;
    if (header_len + inline_len + payload_len != sample.payload.len) return null;
    const inline_qos = sample.payload[header_len .. header_len + inline_len];
    return .{
        .payload_offset = header_len + inline_len,
        .payload_len = payload_len,
        .header = header,
        .related_identity = parseRelatedIdentity(inline_qos),
        .inline_qos = inline_qos,
    };
}

const BatchHeader = struct {
    writer_guid: types.Guid,
    first_sn: types.SequenceNumber,
    timestamp: types.Timestamp,
    count: u32,
    inline_qos_len: u32,
};

fn writeBatchHeader(
    buffer: []u8,
    writer_guid: types.Guid,
    first_sn: types.SequenceNumber,
    timestamp: types.Timestamp,
    count: usize,
    inline_len: usize,
) void {
    writeU32(buffer, 0, magic_batch);
    writeU16(buffer, 4, version);
    writeU16(buffer, 6, 0);
    const guid = writer_guid.toBytes();
    @memcpy(buffer[8..24], &guid);
    writeI32(buffer, 24, first_sn.high);
    writeU32(buffer, 28, first_sn.low);
    writeI32(buffer, 32, timestamp.seconds);
    writeU32(buffer, 36, timestamp.fraction);
    writeU32(buffer, 40, @intCast(count));
    writeU32(buffer, 44, @intCast(inline_len));
    writeU32(buffer, 48, 0);
    writeU32(buffer, 52, 0);
    writeU32(buffer, 56, 0);
    writeU32(buffer, 60, 0);
}

fn readBatchHeader(buffer: []const u8) ?BatchHeader {
    if (buffer.len < batch_header_len) return null;
    if (readU32(buffer, 0) != magic_batch) return null;
    if (readU16(buffer, 4) != version) return null;
    var guid_bytes: [16]u8 = undefined;
    @memcpy(&guid_bytes, buffer[8..24]);
    const inline_len = readU32(buffer, 44);
    if (inline_len > buffer.len - batch_header_len) return null;
    // Every record needs at least its 4-byte length prefix.
    const records_len = buffer.len - batch_header_len - inline_len;
    const count = readU32(buffer, 40);
    if (count > records_len / 4) return null;
    return .{
        .writer_guid = types.Guid.fromBytes(guid_bytes),
        .first_sn = .{ .high = readI32(buffer, 24), .low = readU32(buffer, 28) },
        .timestamp = .{ .seconds = readI32(buffer, 32), .fraction = readU32(buffer, 36) },
        .count = count,
        .inline_qos_len = inline_len,
    };
}

fn batchRecordsSize(payloads: []const []const u8) usize {
    var total: usize = 0;
    for (payloads) |payload| total += 4 + payload.len;
    return total;
}

/// Number of leading samples that fit in one batch envelope block.
fn fitBatchChunk(payloads: []const []const u8, inline_len: usize, capacity: u64) usize {
    var bytes: u64 = batch_header_len + inline_len;
    var count: usize = 0;
    for (payloads) |payload| {
        const add: u64 = 4 + payload.len;
        if (bytes + add > capacity) break;
        bytes += add;
        count += 1;
    }
    return count;
}

fn parseRelatedIdentity(inline_qos: []const u8) ?types.SampleIdentity {
    if (inline_qos.len == 0) return null;
    const value = (parameter.find(inline_qos, .little, parameter.PID_RELATED_SAMPLE_IDENTITY) catch null) orelse
        (parameter.find(inline_qos, .little, parameter.PID_RELATED_SAMPLE_IDENTITY_CUSTOM) catch null) orelse
        return null;
    return types.SampleIdentity.decodeValue(value, .little);
}

fn durationNanos(duration: types.Duration) ?u64 {
    if (duration.isInfinite()) return null;
    const nanos = duration.toNanos();
    if (nanos <= 0) return null;
    return @intCast(nanos);
}

fn mapWriterQos(q: qos_mod.WriterQos) ipc.core.qos.Qos {
    return .{
        .reliability = if (q.reliability.kind == .reliable) .reliable else .best_effort,
        .durability = if (q.durability.kind == .transient_local) .transient_local else .@"volatile",
        .history = if (q.history.kind == .keep_all) .keep_all else .keep_last,
        .depth = @intCast(@max(q.history.depth, 1)),
        .deadline_ns = durationNanos(q.deadline),
        .lifespan_ns = durationNanos(q.lifespan),
        .liveliness_lease_ns = durationNanos(q.liveliness.lease_duration),
    };
}

fn mapReaderQos(q: qos_mod.ReaderQos) ipc.core.qos.Qos {
    return .{
        .reliability = if (q.reliability.kind == .reliable) .reliable else .best_effort,
        .durability = if (q.durability.kind == .transient_local) .transient_local else .@"volatile",
        .history = if (q.history.kind == .keep_all) .keep_all else .keep_last,
        .depth = @intCast(@max(q.history.depth, 1)),
        .deadline_ns = durationNanos(q.deadline),
        .liveliness_lease_ns = durationNanos(q.liveliness.lease_duration),
    };
}

test {
    _ = @import("local_ipc/wakeup.zig");
}
