//! Daemonless filesystem service registry.
//!
//! A topic creator writes a small metadata file under a registry directory and
//! creates a named POSIX shared-memory segment (`shm_open`). Peers discover the
//! topic by name, read the metadata, and attach the named segment directly.
//! There is no broker process on the data or control path.
//!
//! Creation is atomic: the metadata is written to a temporary file and
//! hard-linked into place; `link` fails if another creator won the race. The
//! loser unlinks its own segment and attaches the winner's. A dead owner is
//! detected by pid liveness; `reap` unlinks its metadata and segment name.

const std = @import("std");
const builtin = @import("builtin");
const ipc = @import("ipc");
const posix = std.posix;
const abi = ipc.abi;
const qos_mod = ipc.core.qos;
const platform = ipc.platform;
const Topic = ipc.shm.topic.Topic;
const topic_mod = ipc.shm.topic;

pub const magic: u64 = 0x434D_5A46_5352_4547; // "CMZFSREG"
pub const version: u32 = 1;
pub const max_name: usize = 64;
pub const max_shm_name: usize = 96;

pub const Entry = extern struct {
    magic: u64 = magic,
    version: u32 = version,
    _pad0: u32 = 0,
    name: [max_name]u8 = [_]u8{0} ** max_name,
    shm_name: [max_shm_name]u8 = [_]u8{0} ** max_shm_name,
    owner_pid: u32 = 0,
    segment_id: u32 = 0,
    total_size: u64 = 0,
    block_size: u64 = 0,
    block_count: u64 = 0,
    ring_capacity: u64 = 0,
    max_subscribers: u32 = 1,
    history_depth: u32 = 0,
    user_header_bytes: u16 = 0,
    payload_alignment: u16 = 8,
    qos_reliability: u8 = 0,
    qos_history: u8 = 0,
    qos_durability: u8 = 0,
    qos_liveliness: u8 = 0,
    qos_overflow: u8 = 0,
    _pad1: [3]u8 = [_]u8{0} ** 3,
    qos_depth: u32 = 16,
    deadline_ns: u64 = 0,
    lifespan_ns: u64 = 0,
    lease_ns: u64 = 0,
    generation: u64 = 0,
    created_ns: u64 = 0,

    pub fn nameSlice(self: *const Entry) []const u8 {
        const len = std.mem.indexOfScalar(u8, &self.name, 0) orelse self.name.len;
        return self.name[0..len];
    }

    pub fn shmNameSlice(self: *const Entry) []const u8 {
        const len = std.mem.indexOfScalar(u8, &self.shm_name, 0) orelse self.shm_name.len;
        return self.shm_name[0..len];
    }

    pub fn qos(self: *const Entry) !qos_mod.Qos {
        return .{
            .reliability = std.enums.fromInt(qos_mod.Reliability, self.qos_reliability) orelse
                return error.InvalidEntry,
            .history = std.enums.fromInt(qos_mod.History, self.qos_history) orelse
                return error.InvalidEntry,
            .durability = std.enums.fromInt(qos_mod.Durability, self.qos_durability) orelse
                return error.InvalidEntry,
            .liveliness = std.enums.fromInt(qos_mod.Liveliness, self.qos_liveliness) orelse
                return error.InvalidEntry,
            .overflow = std.enums.fromInt(qos_mod.OverflowPolicy, self.qos_overflow) orelse
                return error.InvalidEntry,
            .depth = self.qos_depth,
            .deadline_ns = if (self.deadline_ns != 0) self.deadline_ns else null,
            .lifespan_ns = if (self.lifespan_ns != 0) self.lifespan_ns else null,
            .liveliness_lease_ns = if (self.lease_ns != 0) self.lease_ns else null,
        };
    }
};

pub const OpenResult = struct {
    topic: *Topic,
    created: bool,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    root: []const u8,

    pub fn init(allocator: std.mem.Allocator, root: []const u8) Registry {
        return .{ .allocator = allocator, .root = root };
    }

    pub fn createOrOpen(self: Registry, name: []const u8, config: topic_mod.CreateConfig) !OpenResult {
        try self.ensureRoot();
        const lock = try self.lockMutations();
        defer _ = std.c.close(lock);
        if (try self.openWithCleanup(name, config.max_mapping_bytes, true)) |topic| return .{ .topic = topic, .created = false };

        var shm_buf: [max_shm_name]u8 = undefined;
        // macOS limits POSIX shm names to 31 bytes including the leading
        // slash. Keep the generated name at 30 bytes so the same format works
        // on Linux and macOS: "/cz-" + 8 hex + "-" + 8 hex + "-" + 8 hex.
        const shm_name = try std.fmt.bufPrint(&shm_buf, "/cz-{x}-{x}-{x}", .{
            @as(u32, @truncate(hashName(name))),
            platform.pid(),
            platform.randomU32(),
        });
        var topic_config = config;
        topic_config.name = name;
        const topic = try Topic.createNamed(self.allocator, topic_config, shm_name);
        errdefer unlinkShm(shm_name);
        // The race-loser path may return another creator's topic, so a plain
        // `errdefer` is not enough: the local topic must be released on both
        // error and losing the race, but not on the success path.
        var keep_topic = false;
        defer if (!keep_topic) topic.deinit();

        const entry = entryFromTopic(name, shm_name, topic);
        var meta_buf: [256]u8 = undefined;
        const meta = try self.metaPathZ(name, &meta_buf);
        var temp_buf: [256]u8 = undefined;
        const temp = try std.fmt.bufPrintZ(&temp_buf, "{s}/.tmp-{d}-{x}", .{
            self.root,
            platform.pid(),
            platform.randomU32(),
        });
        try writeFile(temp.ptr, std.mem.asBytes(&entry), true);
        defer _ = std.c.unlink(temp.ptr);

        if (std.c.link(temp.ptr, meta.ptr) != 0) {
            // Another creator won the race; drop our segment and attach theirs.
            unlinkShm(shm_name);
            // Release the losing candidate before mapping the winner, so
            // this call never holds two complete mappings under one budget.
            topic.deinit();
            keep_topic = true;
            var attempt: usize = 0;
            while (attempt < 100) : (attempt += 1) {
                if (try self.openWithCleanup(name, config.max_mapping_bytes, true)) |existing| return .{ .topic = existing, .created = false };
                platform.sleepNanos(1_000_000);
            }
            return error.CreateFailed;
        }
        keep_topic = true;
        return .{ .topic = topic, .created = true };
    }

    pub fn open(self: Registry, name: []const u8) !?*Topic {
        return self.openBounded(name, std.math.maxInt(u64));
    }

    /// Read a descriptor without mmap or heap allocation. Missing names
    /// return null; malformed records and I/O errors remain distinguishable.
    pub fn metadata(self: Registry, name: []const u8) !?Entry {
        var meta_buf: [256]u8 = undefined;
        const meta = self.metaPathZ(name, &meta_buf) catch return null;
        const entry = (try @import("fs_registry/metadata.zig").read(Entry, meta.ptr)) orelse return null;
        if (entry.magic != magic or entry.version != version or
            !std.mem.eql(u8, entry.nameSlice(), name)) return error.InvalidEntry;
        const qos = try entry.qos();
        qos.validate() catch return error.InvalidEntry;
        return entry;
    }

    /// Enforce the caller's mapping budget against the validated segment
    /// header before mmap, including when another creator wins the race.
    pub fn openBounded(self: Registry, name: []const u8, max_mapping_bytes: u64) !?*Topic {
        return self.openWithCleanup(name, max_mapping_bytes, false);
    }

    fn openWithCleanup(self: Registry, name: []const u8, max_mapping_bytes: u64, locked: bool) !?*Topic {
        const entry = (self.metadata(name) catch return null) orelse return null;
        if (!platform.processAlive(entry.owner_pid)) {
            self.removeStale(&entry, locked);
            return null;
        }
        const qos = entry.qos() catch {
            self.removeStale(&entry, locked);
            return null;
        };
        const topic = Topic.attachNamedBounded(self.allocator, entry.shmNameSlice(), qos, max_mapping_bytes) catch |err| switch (err) {
            error.DoesNotExist => {
                self.removeStale(&entry, locked);
                return null;
            },
            else => return err,
        };
        // The name is only a lookup key; verify that the attached segment is
        // the one described by the metadata. This rejects stale metadata and
        // a recycled/colliding shm name instead of silently using the wrong
        // queue geometry or QoS.
        if (topic.segmentId() != entry.segment_id or
            topic.header.generation != entry.generation or
            topic.header.total_size != entry.total_size)
        {
            topic.deinit();
            self.removeStale(&entry, locked);
            return null;
        }
        return topic;
    }

    /// Return every valid metadata entry. The caller owns the returned slice;
    /// names are fixed-size arrays inside `Entry`, so no per-name allocation
    /// is needed.
    pub fn list(self: Registry, allocator: std.mem.Allocator) ![]Entry {
        var root_buf: [256]u8 = undefined;
        const root = std.fmt.bufPrintZ(&root_buf, "{s}", .{self.root}) catch return error.NameTooLong;
        const dir = std.c.opendir(root.ptr) orelse return &.{};
        defer _ = std.c.closedir(dir);

        var out: std.ArrayList(Entry) = .empty;
        errdefer out.deinit(allocator);
        while (std.c.readdir(dir)) |item| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&item.name)));
            if (!std.mem.endsWith(u8, name, ".meta")) continue;
            var path_buf: [256]u8 = undefined;
            const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ self.root, name }) catch continue;
            var entry: Entry = undefined;
            if (!readEntry(path.ptr, &entry)) continue;
            if (entry.magic != magic or entry.version != version) continue;
            try out.append(allocator, entry);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Remove a topic's metadata and segment name. Returns true when an entry
    /// was found and removed.
    pub fn remove(self: Registry, name: []const u8) bool {
        const lock = self.lockMutations() catch return false;
        defer _ = std.c.close(lock);
        return self.removeLocked(name, null);
    }

    /// Retire only the generation the caller owns.
    pub fn retire(self: Registry, name: []const u8, segment_id: u32, generation: u64) bool {
        const lock = self.lockMutations() catch return false;
        defer _ = std.c.close(lock);
        return self.removeLocked(name, .{ .segment_id = segment_id, .generation = generation });
    }

    const Identity = struct { segment_id: u32, generation: u64 };

    fn removeLocked(self: Registry, name: []const u8, expected: ?Identity) bool {
        var meta_buf: [256]u8 = undefined;
        const meta = self.metaPathZ(name, &meta_buf) catch return false;
        var entry: Entry = undefined;
        if (!readEntry(meta.ptr, &entry) or entry.magic != magic or entry.version != version) return false;
        if (!std.mem.eql(u8, entry.nameSlice(), name)) return false;
        if (expected) |id| {
            if (entry.segment_id != id.segment_id or entry.generation != id.generation) return false;
        }
        unlinkShm(entry.shmNameSlice());
        return std.c.unlink(meta.ptr) == 0;
    }

    /// Scan the registry and remove entries whose owner process is dead.
    pub fn reap(self: Registry) usize {
        const lock = self.lockMutations() catch return 0;
        defer _ = std.c.close(lock);
        var root_buf: [256]u8 = undefined;
        const root = std.fmt.bufPrintZ(&root_buf, "{s}", .{self.root}) catch return 0;
        const dir = std.c.opendir(root.ptr) orelse return 0;
        defer _ = std.c.closedir(dir);

        var reaped: usize = 0;
        while (std.c.readdir(dir)) |item| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&item.name)));
            if (!std.mem.endsWith(u8, name, ".meta")) continue;
            var path_buf: [256]u8 = undefined;
            const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ self.root, name }) catch continue;
            var entry: Entry = undefined;
            if (!readEntry(path.ptr, &entry)) continue;
            if (entry.magic != magic or entry.version != version) continue;
            if (platform.processAlive(entry.owner_pid)) continue;
            if (self.removeLocked(entry.nameSlice(), .{ .segment_id = entry.segment_id, .generation = entry.generation })) {
                reaped += 1;
            }
        }
        return reaped;
    }

    fn ensureRoot(self: Registry) !void {
        var root_buf: [256]u8 = undefined;
        const root = std.fmt.bufPrintZ(&root_buf, "{s}", .{self.root}) catch return error.NameTooLong;
        if (std.c.opendir(root.ptr)) |dir| {
            _ = std.c.closedir(dir);
            return;
        }
        if (std.c.mkdir(root.ptr, 0o755) != 0) {
            if (std.c.opendir(root.ptr)) |dir| {
                _ = std.c.closedir(dir);
                return;
            }
            return error.CreateFailed;
        }
    }

    fn metaPathZ(self: Registry, name: []const u8, buf: *[256]u8) ![:0]u8 {
        return std.fmt.bufPrintZ(buf, "{s}/{x}.meta", .{ self.root, hashName(name) }) catch
            return error.NameTooLong;
    }

    fn removeStale(self: Registry, entry: *const Entry, locked: bool) void {
        if (locked) {
            _ = self.removeLocked(entry.nameSlice(), .{ .segment_id = entry.segment_id, .generation = entry.generation });
        } else {
            _ = self.retire(entry.nameSlice(), entry.segment_id, entry.generation);
        }
    }

    /// Serialize metadata replacement and removal on the registry directory.
    fn lockMutations(self: Registry) !std.posix.fd_t {
        var buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrintZ(&buffer, "{s}", .{self.root});
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
        if (fd < 0) return error.RegistryOpenFailed;
        errdefer _ = std.c.close(fd);
        while (true) {
            const rc = std.c.flock(fd, std.posix.LOCK.EX);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return fd,
                .INTR => continue,
                else => return error.RegistryLockFailed,
            }
        }
    }
};

fn entryFromTopic(name: []const u8, shm_name: []const u8, topic: *Topic) Entry {
    var entry = Entry{};
    copyName(&entry.name, name);
    copyName(&entry.shm_name, shm_name);
    entry.owner_pid = topic.header.owner_pid;
    entry.segment_id = topic.header.segment_id;
    entry.total_size = topic.header.total_size;
    entry.block_size = topic.header.block_size;
    entry.block_count = topic.header.block_count;
    entry.ring_capacity = topic.header.ring_capacity;
    entry.max_subscribers = topic.header.max_subscribers;
    entry.history_depth = topic.header.history_depth;
    entry.user_header_bytes = topic.header.user_header_bytes;
    entry.payload_alignment = topic.header.payload_alignment;
    entry.qos_reliability = @intFromEnum(topic.qos.reliability);
    entry.qos_history = @intFromEnum(topic.qos.history);
    entry.qos_durability = @intFromEnum(topic.qos.durability);
    entry.qos_liveliness = @intFromEnum(topic.qos.liveliness);
    entry.qos_overflow = @intFromEnum(topic.qos.overflow);
    entry.qos_depth = topic.qos.depth;
    entry.deadline_ns = topic.qos.deadline_ns orelse 0;
    entry.lifespan_ns = topic.qos.lifespan_ns orelse 0;
    entry.lease_ns = topic.qos.liveliness_lease_ns orelse 0;
    entry.generation = topic.header.generation;
    entry.created_ns = platform.epochNanos();
    return entry;
}

fn copyName(destination: anytype, value: []const u8) void {
    @memset(destination, 0);
    const length = @min(value.len, destination.len);
    @memcpy(destination[0..length], value[0..length]);
}

fn writeFile(path: [*:0]const u8, bytes: []const u8, exclusive: bool) !void {
    const flags: std.c.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = exclusive,
        .TRUNC = !exclusive,
        .CLOEXEC = true,
    };
    const fd = std.c.open(path, flags, @as(c_uint, 0o600));
    if (fd < 0) return error.CreateFailed;
    defer _ = std.c.close(fd);
    errdefer if (exclusive) {
        _ = std.c.unlink(path);
    };
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (written <= 0) return error.WriteFailed;
        offset += @intCast(written);
    }
}

fn readEntry(path: [*:0]const u8, entry: *Entry) bool {
    const flags: std.c.O = .{ .ACCMODE = .RDONLY };
    const fd = std.c.open(path, flags, @as(c_uint, 0));
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    var offset: usize = 0;
    const bytes = std.mem.asBytes(entry);
    while (offset < bytes.len) {
        const read = std.c.read(fd, bytes[offset..].ptr, bytes.len - offset);
        if (read <= 0) return false;
        offset += @intCast(read);
    }
    return true;
}

fn unlinkShm(shm_name: []const u8) void {
    if (shm_name.len == 0 or shm_name.len >= 108 or shm_name[0] != '/') return;
    var buf: [108]u8 = [_]u8{0} ** 108;
    @memcpy(buf[0..shm_name.len], shm_name);
    _ = std.c.shm_unlink(@ptrCast(&buf));
}

fn hashName(name: []const u8) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (name) |byte| {
        hash ^= byte;
        hash *%= 0x100000001b3;
    }
    return hash;
}

test "fs_registry: metadata lookup is bounded and preserves allocation and fd ownership" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-fsmeta-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const registry = Registry.init(failing.allocator(), root);
    const name = "metadata/sample";
    const opened = try registry.createOrOpen(name, .{ .block_size = 128, .block_count = 2, .ring_capacity = 2 });
    defer opened.topic.deinit();
    defer _ = registry.remove(name);
    const expected = (try registry.metadata(name)).?;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const countFds = struct {
        fn count() !usize {
            if (@import("builtin").os.tag != .linux) return 0;
            const dir = std.c.opendir("/proc/self/fd") orelse return error.OpenFailed;
            defer _ = std.c.closedir(dir);
            var total: usize = 0;
            while (std.c.readdir(dir)) |item| {
                const item_name = std.mem.span(@as([*:0]const u8, @ptrCast(&item.name)));
                if (item_name.len != 0 and item_name[0] != '.') total += 1;
            }
            return total;
        }
    }.count;
    const fds = try countFds();
    for (0..32) |_| {
        const metadata = (try registry.metadata(name)).?;
        try std.testing.expectEqual(opened.topic.segmentId(), metadata.segment_id);
        try std.testing.expectEqual(opened.topic.header.generation, metadata.generation);
        try std.testing.expectEqualStrings(name, metadata.nameSlice());
    }
    try std.testing.expect((try registry.metadata("missing")) == null);
    try std.testing.expectEqual(fds, try countFds());
    try std.testing.expect(!failing.has_induced_failure);
    var meta_buf: [256]u8 = undefined;
    const meta = try registry.metaPathZ(name, &meta_buf);
    var malformed = expected;
    malformed.name[0] ^= 1;
    try writeFile(meta.ptr, std.mem.asBytes(&malformed), false);
    defer writeFile(meta.ptr, std.mem.asBytes(&expected), false) catch {};
    try std.testing.expectError(error.InvalidEntry, registry.metadata(name));
    try std.testing.expect((try registry.open(name)) == null);
    var bad_buf: [256]u8 = undefined;
    const bad = try registry.metaPathZ("directory", &bad_buf);
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdir(bad.ptr, @as(c_uint, 0o700)));
    defer _ = std.c.rmdir(bad.ptr);
    try std.testing.expectError(error.ReadFailed, registry.metadata("directory"));
}

test "fs_registry: create, open and remove a named topic" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-fsreg-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);

    const registry = Registry.init(std.testing.allocator, root);
    const result = try registry.createOrOpen("fs/topic", .{
        .block_size = 128,
        .block_count = 8,
        .ring_capacity = 4,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer result.topic.deinit();
    try std.testing.expect(result.created);

    const opened = (try registry.open("fs/topic")).?;
    defer opened.deinit();
    try std.testing.expectEqual(result.topic.segmentId(), opened.segmentId());

    var subscriber = try opened.subscribe();
    defer subscriber.deinit();
    var publisher = result.topic.publisher();
    try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publishSlice("fs"));
    var received = (try subscriber.take()) orelse return error.MissingSample;
    defer received.release();
    try std.testing.expectEqualStrings("fs", received.payload);

    try std.testing.expect(registry.remove("fs/topic"));
    try std.testing.expect((try registry.open("fs/topic")) == null);
}

test "fs_registry: a forked process opens the named topic without a broker" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-fsreg-proc-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);

    const registry = Registry.init(std.testing.allocator, root);
    const result = try registry.createOrOpen("fs/proc", .{
        .block_size = 128,
        .block_count = 16,
        .ring_capacity = 8,
        .spsc = true,
        .track_stats = true,
        .max_subscribers = 2,
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block },
    });
    defer result.topic.deinit();

    var pipe_fds: [2]posix.fd_t = undefined;
    if (std.c.pipe(&pipe_fds) != 0) return error.PipeFailed;
    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(pipe_fds[0]);
        _ = std.c.close(pipe_fds[1]);
        return error.ForkFailed;
    }
    if (pid == 0) {
        _ = std.c.close(pipe_fds[0]);
        const child_registry = Registry.init(std.testing.allocator, root);
        const topic = (child_registry.open("fs/proc") catch std.c._exit(10)) orelse std.c._exit(11);
        var subscriber = topic.subscribe() catch std.c._exit(12);
        const ready = [_]u8{'r'};
        _ = std.c.write(pipe_fds[1], &ready, 1);
        const received = (subscriber.takeSpinBlocking(1_000_000_000, 50_000) catch
            std.c._exit(13)) orelse std.c._exit(14);
        var sample = received;
        sample.release();
        const done = [_]u8{'d'};
        _ = std.c.write(pipe_fds[1], &done, 1);
        subscriber.deinit();
        topic.deinit();
        _ = std.c.close(pipe_fds[1]);
        std.c._exit(0);
    }

    _ = std.c.close(pipe_fds[1]);
    var byte: [1]u8 = undefined;
    if (std.c.read(pipe_fds[0], &byte, 1) != 1 or byte[0] != 'r') {
        _ = std.c.close(pipe_fds[0]);
        return error.ChildFailed;
    }
    var publisher = result.topic.publisher();
    try std.testing.expectEqual(topic_mod.PublishResult.published, try publisher.publishSlice("proc"));
    if (std.c.read(pipe_fds[0], &byte, 1) != 1 or byte[0] != 'd') {
        _ = std.c.close(pipe_fds[0]);
        return error.ChildFailed;
    }
    _ = std.c.close(pipe_fds[0]);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "fs_registry: bounded create and attach retain valid metadata" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-fsreg-budget-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);
    const registry = Registry.init(std.testing.allocator, root);
    const created = try registry.createOrOpen("budget/topic", .{ .block_size = 4096, .block_count = 2, .ring_capacity = 2 });
    defer created.topic.deinit();
    defer _ = registry.remove("budget/topic");
    const limit = created.topic.segment.mappedSize();
    try std.testing.expectError(error.SegmentTooLarge, registry.openBounded("budget/topic", limit - 1));
    try std.testing.expectError(error.SegmentTooLarge, registry.createOrOpen("budget/topic", .{ .max_mapping_bytes = limit - 1 }));
    try std.testing.expectError(error.SegmentTooLarge, registry.createOrOpen("budget/new", .{ .block_size = 4096, .block_count = 2, .ring_capacity = 2, .max_mapping_bytes = limit - 1 }));
    try std.testing.expect((try registry.open("budget/new")) == null);
    const opened = (try registry.openBounded("budget/topic", limit)).?;
    defer opened.deinit();
    try std.testing.expectEqual(created.topic.segmentId(), opened.segmentId());
    try std.testing.expectEqual(limit, opened.segment.mappedSize());
}

test "fs_registry: delayed retirement cannot remove a replacement" {
    var buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrintZ(&buf, "/tmp/commz-retire-{d}", .{platform.pid()});
    defer _ = std.c.rmdir(root.ptr);
    const registry = Registry.init(std.testing.allocator, root);
    const config = topic_mod.CreateConfig{ .block_size = 128, .block_count = 2, .ring_capacity = 2 };
    const first = try registry.createOrOpen("sample", config);
    defer first.topic.deinit();
    const first_generation = first.topic.header.generation;
    try std.testing.expect(registry.retire("sample", first.topic.segmentId(), first_generation));
    const second = try registry.createOrOpen("sample", config);
    defer second.topic.deinit();
    defer _ = registry.retire("sample", second.topic.segmentId(), second.topic.header.generation);
    try std.testing.expect(second.created);
    try std.testing.expect(!registry.retire("sample", first.topic.segmentId(), first_generation));
    try std.testing.expectEqual(second.topic.segmentId(), (try registry.metadata("sample")).?.segment_id);
}

test "fs_registry: create replaces a topic left by a dead process" {
    var buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrintZ(&buf, "/tmp/commz-replace-{d}", .{platform.pid()});
    defer _ = std.c.rmdir(root.ptr);
    const registry = Registry.init(std.testing.allocator, root);
    defer _ = registry.remove("sample");
    const config = topic_mod.CreateConfig{ .block_size = 128, .block_count = 2, .ring_capacity = 2 };

    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        _ = registry.createOrOpen("sample", config) catch std.c._exit(1);
        std.c._exit(0);
    }
    var status: c_int = 0;
    if (std.c.waitpid(child, &status, 0) != child) return error.ChildFailed;
    try std.testing.expectEqual(@as(c_int, 0), status);
    const previous = (try registry.metadata("sample")) orelse return error.MissingTopic;

    const replacement = try registry.createOrOpen("sample", config);
    defer replacement.topic.deinit();
    try std.testing.expect(replacement.created);
    try std.testing.expect(!registry.retire("sample", previous.segment_id, previous.generation));
    try std.testing.expectEqual(replacement.topic.segmentId(), (try registry.metadata("sample")).?.segment_id);
}
