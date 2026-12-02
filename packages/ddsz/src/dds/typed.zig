//! Typed DataWriter/DataReader wrappers on top of the untyped RTPS data path.
//!
//! Serialization uses the comptime CDR1 codec. The writer reuses one scratch
//! buffer across samples; the reader decodes from the queued payload.

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("../rtps/types.zig");
const filter_mod = @import("filter.zig");
const content_filter = @import("content_filter.zig");
const key_mod = @import("key.zig");
const participant_mod = @import("participant.zig");
const waitset_mod = @import("waitset.zig");
const status_mod = @import("status.zig");
const xtypes = @import("xtypes.zig");

/// Attach a runtime XTypes registration to `options` when the caller did not
/// provide one. The returned buffers must stay alive until the participant
/// has copied the type information.
fn withTypeInfo(
    gpa: std.mem.Allocator,
    comptime T: type,
    comptime key_fields: []const []const u8,
    type_name: []const u8,
    options: *participant_mod.WriterOptions,
) !?xtypes.Owned {
    if (options.type_info != null) return null;
    return try xtypes.buildOwned(gpa, T, key_fields, type_name);
}

fn withReaderTypeInfo(
    gpa: std.mem.Allocator,
    comptime T: type,
    comptime key_fields: []const []const u8,
    type_name: []const u8,
    options: *participant_mod.ReaderOptions,
) !?xtypes.Owned {
    if (options.type_info != null) return null;
    return try xtypes.buildOwned(gpa, T, key_fields, type_name);
}

pub fn Writer(comptime T: type) type {
    return struct {
        const Self = @This();

        const FilterEntry = struct {
            expression: filter_mod.Expression(T),
            signature: [16]u8,
        };
        const FilterContext = struct {
            gpa: std.mem.Allocator,
            mutex: participant_mod.SpinLock = .{},
            entries: std.AutoHashMapUnmanaged(types.Guid, *FilterEntry) = .empty,
            has_filters: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        };

        participant: *participant_mod.Participant,
        local: *participant_mod.LocalWriter,
        version: cdr.Version = .v1,
        collection_profile: cdr.CollectionProfile = .standard,
        scratch: std.ArrayList(u8) = .empty,
        filter_context: ?*FilterContext = null,

        pub fn init(
            participant: *participant_mod.Participant,
            topic_name: []const u8,
            type_name: []const u8,
            options: participant_mod.WriterOptions,
        ) !Self {
            return initWithKeyFields(participant, topic_name, type_name, options, &.{});
        }

        pub fn initWithKeyFields(
            participant: *participant_mod.Participant,
            topic_name: []const u8,
            type_name: []const u8,
            options: participant_mod.WriterOptions,
            comptime key_fields: []const []const u8,
        ) !Self {
            var opts = options;
            var owned = try withTypeInfo(participant.gpa, T, key_fields, type_name, &opts);
            defer if (owned) |*o| o.deinit(participant.gpa);
            if (owned) |*o| opts.type_info = o.registration();
            const local = try participant.createWriter(topic_name, type_name, opts);
            const filter_context = participant.gpa.create(FilterContext) catch |err| {
                participant.destroyWriter(local);
                return err;
            };
            filter_context.* = .{ .gpa = participant.gpa };
            local.setContentFilterCallback(filter_context, contentFilterCallback);
            const version: cdr.Version = if (options.qos.data_representation == 2) .v2 else .v1;
            return .{
                .participant = participant,
                .local = local,
                .version = version,
                .collection_profile = options.collection_profile,
                .filter_context = filter_context,
            };
        }

        fn contentFilterCallback(
            context: ?*anyopaque,
            reader: types.Guid,
            property: ?content_filter.Property,
        ) void {
            const ctx: *FilterContext = @ptrCast(@alignCast(context.?));
            ctx.mutex.lock();
            defer ctx.mutex.unlock();
            defer ctx.has_filters.store(ctx.entries.count() != 0, .release);
            if (ctx.entries.fetchRemove(reader)) |old| {
                old.value.expression.deinit();
                ctx.gpa.destroy(old.value);
            }
            const prop = property orelse return;
            if (prop.filter_expression.len == 0) return;
            const entry = ctx.gpa.create(FilterEntry) catch return;
            entry.expression = filter_mod.Expression(T).initWithParams(
                ctx.gpa,
                prop.filter_expression,
                prop.expression_parameters,
            ) catch {
                ctx.gpa.destroy(entry);
                return;
            };
            entry.signature = content_filter.signature(prop);
            ctx.entries.put(ctx.gpa, reader, entry) catch {
                entry.expression.deinit();
                ctx.gpa.destroy(entry);
            };
        }

        /// Delete the underlying DataWriter and free the scratch buffer.
        pub fn deinit(self: *Self) void {
            if (self.filter_context) |ctx| {
                self.local.setContentFilterCallback(null, null);
                ctx.mutex.lock();
                var it = ctx.entries.valueIterator();
                while (it.next()) |entry| {
                    entry.*.expression.deinit();
                    ctx.gpa.destroy(entry.*);
                }
                ctx.entries.deinit(ctx.gpa);
                ctx.mutex.unlock();
                ctx.gpa.destroy(ctx);
                self.filter_context = null;
            }
            self.scratch.deinit(self.participant.gpa);
            self.participant.destroyWriter(self.local);
        }

        /// Serialize `value` into the writer scratch buffer with the XCDR
        /// representation selected by the writer version and type
        /// extensibility, padded to a 4-byte body.
        fn serialize(self: *Self, value: T) ![]const u8 {
            self.scratch.clearRetainingCapacity();
            return self.encodeInto(value, self.participant.gpa, &self.scratch);
        }

        fn encodeInto(self: *Self, value: T, gpa: std.mem.Allocator, buf: *std.ArrayList(u8)) ![]const u8 {
            // XCDR2 encapsulation depends on the top-level extensibility:
            // final types use CDR2, appendable types delimited CDR2 and
            // mutable types PL_CDR2.
            const representation: cdr.RepresentationIdentifier = if (self.version == .v2)
                (if (comptime xtypes.isMutable(T))
                    .pl_cdr2_le
                else if (comptime xtypes.isAppendable(T))
                    .d_cdr2_le
                else
                    .cdr2_le)
            else
                .cdr_le;
            var enc = try cdr.beginEncapsulated(gpa, buf, representation);
            enc.collection_profile = self.collection_profile;
            try enc.write(value);
            // Pad the serialized body to 4 bytes and record the padding in
            // the encapsulation options, as CycloneDDS and FastDDS do.
            const body_len = buf.items.len - cdr.ENCAPSULATION_SIZE;
            const pad = (4 - (body_len % 4)) % 4;
            if (pad != 0) try buf.appendNTimes(gpa, 0, pad);
            std.mem.writeInt(u16, buf.items[2..4], @intCast(pad), .big);
            return buf.items;
        }

        pub fn write(self: *Self, value: T) !void {
            try self.writeInternal(value, null);
        }

        fn hasRemoteFilters(self: *Self) bool {
            const ctx = self.filter_context orelse return false;
            return ctx.has_filters.load(.acquire);
        }

        /// Try the zero-copy send path: serialize into a shared-memory loan
        /// and publish it without copying. Returns false when the local bus
        /// cannot serve the sample or the encoding does not fit a block.
        fn writeLoan(self: *Self, value: T) !bool {
            const max_size = self.local.type_max_size;
            if (max_size == 0) return false;
            var loan = self.participant.tryLoan(self.local, &.{}, 0) orelse return false;
            var fba = std.heap.FixedBufferAllocator.init(loan.payload);
            var list: std.ArrayList(u8) = .empty;
            // Reserve the type's advertised maximum up front. ArrayList growth
            // asks for 1.5x + cache line, which would overflow the block even
            // when the encoded sample fits.
            list.ensureTotalCapacityPrecise(fba.allocator(), max_size) catch {
                loan.discard();
                return false;
            };
            const payload = self.encodeInto(value, fba.allocator(), &list) catch {
                loan.discard();
                return false;
            };
            // The serializer must have grown in place at the block start; if
            // it moved, fall back to the copy path instead of relocating.
            if (payload.ptr != loan.payload.ptr or payload.len > loan.payload.len) {
                loan.discard();
                return false;
            }
            try loan.publish(payload.len);
            return true;
        }

        fn writeInternal(self: *Self, value: T, params: ?participant_mod.WriteParams) !void {
            if (params == null and !self.hasRemoteFilters()) {
                if (try self.writeLoan(value)) return;
            }
            const payload = try self.serialize(value);
            var info_buf: std.ArrayList(u8) = .empty;
            defer info_buf.deinit(self.participant.gpa);
            if (try self.filterInfoFor(value, &info_buf)) {
                return self.local.writeWithFilterInfo(payload, info_buf.items, params orelse .{});
            }
            return self.writeWithoutFilter(payload, params);
        }

        /// Encode PID_CONTENT_FILTER_INFO for `value`. Returns false when the
        /// writer has no remote filters or the info cannot be encoded.
        pub fn filterInfoFor(self: *Self, value: T, info_buf: *std.ArrayList(u8)) !bool {
            const ctx = self.filter_context orelse return false;
            if (!ctx.has_filters.load(.acquire)) return false;
            ctx.mutex.lock();
            defer ctx.mutex.unlock();
            var signatures: [64][16]u8 = undefined;
            var results: [64]bool = undefined;
            var count: usize = 0;
            var it = ctx.entries.valueIterator();
            while (it.next()) |entry| {
                if (count == signatures.len) break;
                signatures[count] = entry.*.signature;
                results[count] = entry.*.expression.matches(value);
                count += 1;
            }
            if (count == 0) return false;
            content_filter.encodeFilterInfo(
                self.participant.gpa,
                info_buf,
                signatures[0..count],
                results[0..count],
                .little,
            ) catch return false;
            return true;
        }

        fn writeWithoutFilter(self: *Self, payload: []const u8, params: ?participant_mod.WriteParams) !void {
            if (params) |p| return self.local.writeWithParams(payload, p);
            return self.local.write(payload);
        }

        pub fn writeEncapsulated(self: *Self, payload: []const u8) !void {
            try self.local.write(payload);
        }

        /// Write with explicit RTPS parameters: a source timestamp and/or the
        /// sample identity this sample replies to (DDS-RPC correlation).
        pub fn writeWithParams(self: *Self, value: T, params: participant_mod.WriteParams) !void {
            try self.writeInternal(value, params);
        }

        /// DDS `write_w_timestamp`: write a sample with an explicit RTPS
        /// source timestamp, restoring any previous override afterwards.
        pub fn writeAt(self: *Self, value: T, timestamp: types.Timestamp) !void {
            const previous = self.local.sourceTimestamp();
            self.local.setSourceTimestamp(timestamp);
            defer self.local.setSourceTimestamp(previous);
            try self.write(value);
        }

        pub fn matchedCount(self: *Self) usize {
            self.participant.mutex.lock();
            defer self.participant.mutex.unlock();
            return self.local.matched.items.len;
        }

        /// DDS `get_matched_subscriptions`: GUIDs of matched remote readers.
        /// Release the returned slice with the allocator used to create it.
        pub fn matchedSubscriptionGuids(self: *Self, gpa: std.mem.Allocator) ![]types.Guid {
            return self.local.matchedSubscriptionGuids(gpa);
        }

        /// Discovered data for every matched remote reader. Release with
        /// `Participant.freeEndpointSnapshot`.
        pub fn matchedSubscriptions(self: *Self, gpa: std.mem.Allocator) ![]participant_mod.RemoteEndpointInfo {
            return self.participant.matchedSubscriptionInfos(self.local, gpa);
        }

        /// DDS `get_matched_subscription_data` for a matched remote reader.
        /// Returns null when the GUID is not in the current match set.
        /// Release with `Participant.freeEndpointInfo`.
        pub fn getMatchedSubscriptionData(
            self: *Self,
            gpa: std.mem.Allocator,
            guid: types.Guid,
        ) !?participant_mod.RemoteEndpointInfo {
            return self.participant.matchedSubscriptionInfo(self.local, gpa, guid);
        }

        /// DDS `get_publication_matched_status`.
        pub fn getPublicationMatchedStatus(self: *Self) status_mod.MatchedStatus {
            return self.local.getPublicationMatchedStatus();
        }

        /// DDS `get_offered_deadline_missed_status`.
        pub fn getOfferedDeadlineMissedStatus(self: *Self) status_mod.DeadlineMissedStatus {
            return self.local.getOfferedDeadlineMissedStatus();
        }

        /// DDS `get_offered_incompatible_qos_status`.
        pub fn getOfferedIncompatibleQosStatus(self: *Self) status_mod.IncompatibleQosStatus {
            return self.local.getOfferedIncompatibleQosStatus();
        }

        /// DDS `get_liveliness_lost_status`.
        pub fn getLivelinessLostStatus(self: *Self) status_mod.CountStatus {
            return self.local.getLivelinessLostStatus();
        }

        /// DDS `get_datawriter_cache_status`.
        pub fn getDataWriterCacheStatus(self: *Self) status_mod.DataWriterCacheStatus {
            return self.local.getDataWriterCacheStatus();
        }

        pub fn instanceHandle(self: *Self) [16]u8 {
            return self.local.instanceHandle();
        }

        pub fn enable(self: *Self) !void {
            return self.local.enable();
        }
    };
}

pub fn Reader(comptime T: type) type {
    return struct {
        const Self = @This();

        const KeyConfig = struct {
            fields: []const []const u8,
            collection_profile: cdr.CollectionProfile = .standard,
        };
        /// Stable context for a ContentFilteredTopic reader. The wrapper may
        /// be moved after creation, so the refresh callback cannot point at
        /// `Self`; the slot owns the current compiled expression instead.
        const FilterSlot = struct {
            participant: *participant_mod.Participant,
            local: *participant_mod.LocalReader,
            cft: *participant_mod.ContentFilteredTopic,
            filter: ?*filter_mod.Expression(T) = null,
        };

        participant: *participant_mod.Participant,
        local: *participant_mod.LocalReader,
        /// Heap-allocated so the callback context stays valid if the reader
        /// wrapper is moved.
        filter: ?*filter_mod.Expression(T) = null,
        /// ContentFilteredTopic filter state, if this reader was created on
        /// one.
        filter_slot: ?*FilterSlot = null,
        /// Heap-allocated key configuration for `initWithKeyFields`.
        key_config: ?*KeyConfig = null,

        pub fn init(
            participant: *participant_mod.Participant,
            topic_name: []const u8,
            type_name: []const u8,
            options: participant_mod.ReaderOptions,
        ) !Self {
            var opts = options;
            var owned = try withReaderTypeInfo(participant.gpa, T, &.{}, type_name, &opts);
            defer if (owned) |*o| o.deinit(participant.gpa);
            if (owned) |*o| opts.type_info = o.registration();
            const local = try participant.createReader(topic_name, type_name, opts);
            return .{ .participant = participant, .local = local };
        }

        /// Create a keyed reader that knows `key_fields`, enabling
        /// `lookupInstance` and `getKeyValue` and advertising key annotations
        /// in its SEDP TypeInformation. The reader caches the serialized key
        /// of each new instance as samples arrive.
        pub fn initWithKeyFields(
            participant: *participant_mod.Participant,
            topic_name: []const u8,
            type_name: []const u8,
            options: participant_mod.ReaderOptions,
            comptime key_fields: []const []const u8,
        ) !Self {
            comptime key_mod.validate(T, key_fields);
            var opts = options;
            opts.with_key = true;
            var owned = try withReaderTypeInfo(participant.gpa, T, key_fields, type_name, &opts);
            defer if (owned) |*o| o.deinit(participant.gpa);
            if (owned) |*o| opts.type_info = o.registration();
            const local = try participant.createReader(topic_name, type_name, opts);
            var self = Self{ .participant = participant, .local = local };
            errdefer self.deinit();
            const config = try participant.gpa.create(KeyConfig);
            config.* = .{ .fields = key_fields, .collection_profile = local.collection_profile };
            self.key_config = config;
            self.local.setKeyExtractor(config, extractKey);
            return self;
        }

        /// Create a content-filtered reader. Samples that do not satisfy the
        /// SQL-like expression are dropped before they enter the reader queue,
        /// so ReadCondition/WaitSet see only matching samples.
        pub fn initFiltered(
            participant: *participant_mod.Participant,
            topic_name: []const u8,
            type_name: []const u8,
            options: participant_mod.ReaderOptions,
            expression: []const u8,
        ) !Self {
            var opts = options;
            var owned = try withReaderTypeInfo(participant.gpa, T, &.{}, type_name, &opts);
            defer if (owned) |*o| o.deinit(participant.gpa);
            if (owned) |*o| opts.type_info = o.registration();
            const local = try participant.createReader(topic_name, type_name, opts);
            const compiled = try participant.gpa.create(filter_mod.Expression(T));
            compiled.* = filter_mod.Expression(T).init(participant.gpa, expression) catch |err| {
                participant.gpa.destroy(compiled);
                return err;
            };
            compiled.collection_profile = local.collection_profile;
            local.setFilter(compiled, filterCallback);
            local.setContentFilter(compiled.sourceText(), compiled.parameters()) catch |err| {
                local.setFilter(null, null);
                compiled.deinit();
                participant.gpa.destroy(compiled);
                participant.destroyReader(local);
                return err;
            };
            return .{ .participant = participant, .local = local, .filter = compiled };
        }

        /// Create a keyed, content-filtered reader: key fields enable
        /// `lookupInstance`/`getKeyValue` and payload key derivation, while
        /// non-matching samples are dropped before they enter the queue.
        pub fn initFilteredWithKeyFields(
            participant: *participant_mod.Participant,
            topic_name: []const u8,
            type_name: []const u8,
            options: participant_mod.ReaderOptions,
            expression: []const u8,
            comptime key_fields: []const []const u8,
        ) !Self {
            comptime key_mod.validate(T, key_fields);
            var self = try Self.initWithKeyFields(participant, topic_name, type_name, options, key_fields);
            errdefer self.deinit();
            const compiled = try participant.gpa.create(filter_mod.Expression(T));
            compiled.* = filter_mod.Expression(T).init(participant.gpa, expression) catch |err| {
                participant.gpa.destroy(compiled);
                return err;
            };
            compiled.collection_profile = self.local.collection_profile;
            self.local.setFilter(compiled, filterCallback);
            self.filter = compiled;
            self.local.setContentFilter(compiled.sourceText(), compiled.parameters()) catch |err| return err;
            return self;
        }

        /// Like `initFiltered`, with `%0`..`%9` replaced by `params`.
        pub fn initFilteredWithParams(
            participant: *participant_mod.Participant,
            topic_name: []const u8,
            type_name: []const u8,
            options: participant_mod.ReaderOptions,
            expression: []const u8,
            params: []const []const u8,
        ) !Self {
            var opts = options;
            var owned = try withReaderTypeInfo(participant.gpa, T, &.{}, type_name, &opts);
            defer if (owned) |*o| o.deinit(participant.gpa);
            if (owned) |*o| opts.type_info = o.registration();
            const local = try participant.createReader(topic_name, type_name, opts);
            const compiled = try participant.gpa.create(filter_mod.Expression(T));
            compiled.* = filter_mod.Expression(T).initWithParams(participant.gpa, expression, params) catch |err| {
                participant.gpa.destroy(compiled);
                return err;
            };
            compiled.collection_profile = local.collection_profile;
            local.setFilter(compiled, filterCallback);
            local.setContentFilter(compiled.sourceText(), compiled.parameters()) catch |err| {
                local.setFilter(null, null);
                compiled.deinit();
                participant.gpa.destroy(compiled);
                participant.destroyReader(local);
                return err;
            };
            return .{ .participant = participant, .local = local, .filter = compiled };
        }

        /// Create a reader on a ContentFilteredTopic. The description's
        /// expression is compiled for T and evaluated locally; changing the
        /// description's expression parameters recompiles it.
        pub fn initOnContentFilteredTopic(
            participant: *participant_mod.Participant,
            cft: *participant_mod.ContentFilteredTopic,
            options: participant_mod.ReaderOptions,
        ) !Self {
            return initOnContentFilteredTopicWithKeyFields(participant, cft, options, &.{});
        }

        /// Keyed variant of `initOnContentFilteredTopic`.
        pub fn initOnContentFilteredTopicWithKeyFields(
            participant: *participant_mod.Participant,
            cft: *participant_mod.ContentFilteredTopic,
            options: participant_mod.ReaderOptions,
            comptime key_fields: []const []const u8,
        ) !Self {
            comptime key_mod.validate(T, key_fields);
            var opts = options;
            if (key_fields.len != 0) opts.with_key = true;
            var owned = try withReaderTypeInfo(participant.gpa, T, key_fields, cft.getTypeName(), &opts);
            defer if (owned) |*o| o.deinit(participant.gpa);
            if (owned) |*o| opts.type_info = o.registration();

            const local = try participant.createReaderOnContentFilteredTopic(cft, opts);
            var self = Self{ .participant = participant, .local = local };
            errdefer self.deinit();

            const slot = try participant.gpa.create(FilterSlot);
            slot.* = .{ .participant = participant, .local = local, .cft = cft };
            self.filter_slot = slot;

            const compiled = try participant.gpa.create(filter_mod.Expression(T));
            compiled.* = filter_mod.Expression(T).initWithParams(
                participant.gpa,
                cft.getFilterExpression(),
                cft.getExpressionParameters(),
            ) catch |err| {
                participant.gpa.destroy(compiled);
                return err;
            };
            slot.filter = compiled;
            compiled.collection_profile = local.collection_profile;
            local.setFilter(compiled, filterCallback);
            local.setContentFilterRefresh(slot, refreshContentFilter);

            if (key_fields.len != 0) {
                const config = try participant.gpa.create(KeyConfig);
                config.* = .{ .fields = key_fields, .collection_profile = local.collection_profile };
                self.key_config = config;
                local.setKeyExtractor(config, extractKey);
            }
            return self;
        }

        fn refreshContentFilter(context: ?*anyopaque) void {
            const slot: *FilterSlot = @ptrCast(@alignCast(context.?));
            const gpa = slot.participant.gpa;
            const compiled = gpa.create(filter_mod.Expression(T)) catch return;
            compiled.* = filter_mod.Expression(T).initWithParams(
                gpa,
                slot.cft.getFilterExpression(),
                slot.cft.getExpressionParameters(),
            ) catch {
                gpa.destroy(compiled);
                return;
            };
            const previous = slot.filter;
            slot.filter = compiled;
            compiled.collection_profile = slot.local.collection_profile;
            slot.local.setFilter(compiled, filterCallback);
            if (previous) |old| {
                old.deinit();
                gpa.destroy(old);
            }
        }

        /// Release the content filter and key configuration (if any) and
        /// delete the DataReader.
        pub fn deinit(self: *Self) void {
            if (self.key_config) |config| {
                self.local.setKeyExtractor(null, null);
                self.participant.gpa.destroy(config);
                self.key_config = null;
            }
            if (self.filter_slot) |slot| {
                self.local.setContentFilterRefresh(null, null);
                self.local.setFilter(null, null);
                if (slot.filter) |compiled| {
                    compiled.deinit();
                    self.participant.gpa.destroy(compiled);
                    slot.filter = null;
                }
                self.participant.gpa.destroy(slot);
                self.filter_slot = null;
            }
            if (self.filter) |compiled| {
                self.local.setFilter(null, null);
                compiled.deinit();
                self.participant.gpa.destroy(compiled);
                self.filter = null;
            }
            self.participant.destroyReader(self.local);
        }

        fn filterCallback(context: ?*anyopaque, payload: []const u8) bool {
            const compiled: *filter_mod.Expression(T) = @ptrCast(@alignCast(context.?));
            return compiled.matchesPayload(payload);
        }

        /// Extract and serialize the key fields of a received payload. Runs
        /// once per new instance under the participant mutex.
        fn extractKey(
            context: ?*anyopaque,
            payload: []const u8,
            out: *std.ArrayList(u8),
            gpa: std.mem.Allocator,
        ) bool {
            const config: *const KeyConfig = @ptrCast(@alignCast(context.?));
            const hdr = cdr.parseEncapsulation(payload) catch return false;
            var dec = cdr.Decoder.initWithVersion(
                payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = config.collection_profile;
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const value = cdr.decodeAlloc(&dec, T, arena.allocator()) catch return false;
            key_mod.serializeKeyFields(T, config.fields, value, gpa, out) catch return false;
            return true;
        }

        /// DDS `lookup_instance`: compute the instance handle for a key value.
        /// Requires a reader created with `initWithKeyFields`.
        pub fn lookupInstance(self: *Self, value: T) ![16]u8 {
            const config = self.key_config orelse return error.KeyFieldsNotConfigured;
            const gpa = self.participant.gpa;
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(gpa);
            try key_mod.serializeKeyFields(T, config.fields, value, gpa, &buf);
            return key_mod.hashBytes(buf.items);
        }

        /// DDS `get_key_value`: decode the key of an instance the reader has
        /// seen. Non-key members are zeroed. Requires a reader created with
        /// `initWithKeyFields`. Variable-length key fields are owned; release
        /// the result with `cdr.freeDecoded(T, &value, gpa)`.
        pub fn getKeyValue(self: *Self, handle: [16]u8) !?T {
            const config = self.key_config orelse return error.KeyFieldsNotConfigured;
            self.participant.mutex.lock();
            defer self.participant.mutex.unlock();
            const bytes = self.local.cachedKeyLocked(handle) orelse return null;
            return try key_mod.deserializeKeyFieldsAlloc(T, config.fields, bytes, self.participant.gpa);
        }

        fn decodeInto(self: *Self, sample: participant_mod.ReceivedSample, value: *T) !void {
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            value.* = try dec.read(T);
        }

        /// Take one sample and decode it into `value`. Returns false when the
        /// queue is empty. Types containing variable-length sequences should
        /// use `takeAlloc` instead.
        pub fn take(self: *Self, value: *T) !bool {
            if (!self.local.isEnabled()) return error.NotEnabled;
            const sample = self.local.take(self.participant.gpa) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            try self.decodeInto(sample, value);
            return true;
        }

        /// Take one sample and return its DDS SampleInfo. Types containing
        /// variable-length sequences should use `takeAlloc` instead.
        pub fn takeSample(self: *Self, value: *T) !?participant_mod.SampleInfo {
            if (!self.local.isEnabled()) return error.NotEnabled;
            const sample = self.local.take(self.participant.gpa) orelse return null;
            defer self.participant.gpa.free(sample.payload);
            // Dispose/unregister control samples carry only the serialized
            // key; the data is meaningless, so leave a zeroed value and let
            // the caller inspect the SampleInfo (instance state and handle).
            if (sample.valid) {
                try self.decodeInto(sample, value);
            } else {
                value.* = std.mem.zeroes(T);
            }
            return sample.info();
        }

        /// Read the oldest unread sample without removing it from the queue.
        /// Returns false when no unread sample is queued.
        pub fn read(self: *Self, value: *T) !bool {
            if (!self.local.isEnabled()) return error.NotEnabled;
            const sample = self.local.read(self.participant.gpa) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            try self.decodeInto(sample, value);
            return true;
        }

        /// Read the oldest unread sample and return its DDS SampleInfo
        /// without removing the sample from the queue.
        pub fn readSample(self: *Self, value: *T) !?participant_mod.SampleInfo {
            if (!self.local.isEnabled()) return error.NotEnabled;
            const sample = self.local.read(self.participant.gpa) orelse return null;
            defer self.participant.gpa.free(sample.payload);
            if (sample.valid) {
                try self.decodeInto(sample, value);
            } else {
                value.* = std.mem.zeroes(T);
            }
            return sample.info();
        }

        /// DDS `read_next_sample`: queue-based readers have no separate
        /// single-sample cursor, so this is `read`.
        pub fn readNextSample(self: *Self, value: *T) !bool {
            return self.read(value);
        }

        /// DDS `take_next_sample`: queue-based readers have no separate
        /// single-sample cursor, so this is `take`.
        pub fn takeNextSample(self: *Self, value: *T) !bool {
            return self.take(value);
        }

        /// DDS `read_w_condition`: read the oldest sample matching a query
        /// condition without removing it from the queue.
        pub fn readWithCondition(self: *Self, value: *T, condition: *QueryCondition(T)) !bool {
            const inner = condition.conditionPtr();
            const sample = self.local.readWithFilter(
                self.participant.gpa,
                inner.sample_states,
                inner.view_states,
                inner.instance_states,
                inner.context,
                inner.predicate,
            ) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            try self.decodeInto(sample, value);
            return true;
        }

        /// DDS `take_w_condition`: take the oldest sample matching a query
        /// condition.
        pub fn takeWithCondition(self: *Self, value: *T, condition: *QueryCondition(T)) !bool {
            const inner = condition.conditionPtr();
            const sample = self.local.takeWithFilter(
                self.participant.gpa,
                inner.sample_states,
                inner.view_states,
                inner.instance_states,
                inner.context,
                inner.predicate,
            ) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            try self.decodeInto(sample, value);
            return true;
        }

        /// DDS `read_w_condition` for a plain ReadCondition (state masks
        /// only).
        pub fn readWithReadCondition(self: *Self, value: *T, condition: *waitset_mod.ReadCondition) !bool {
            const sample = self.local.readWithFilter(
                self.participant.gpa,
                condition.sample_states,
                condition.view_states,
                condition.instance_states,
                null,
                null,
            ) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            try self.decodeInto(sample, value);
            return true;
        }

        /// DDS `take_w_condition` for a plain ReadCondition (state masks
        /// only).
        pub fn takeWithReadCondition(self: *Self, value: *T, condition: *waitset_mod.ReadCondition) !bool {
            const sample = self.local.takeWithFilter(
                self.participant.gpa,
                condition.sample_states,
                condition.view_states,
                condition.instance_states,
                null,
                null,
            ) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            try self.decodeInto(sample, value);
            return true;
        }

        /// Take one sample and decode it with owned sequences. Release with
        /// `cdr.freeDecoded(T, &value, gpa)`.
        pub fn takeAlloc(self: *Self, gpa: std.mem.Allocator) !?T {
            const sample = self.local.take(self.participant.gpa) orelse return null;
            defer self.participant.gpa.free(sample.payload);
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            return try cdr.decodeAlloc(&dec, T, gpa);
        }

        /// Read the oldest unread sample with owned sequences, without
        /// removing it from the queue.
        pub fn readAlloc(self: *Self, gpa: std.mem.Allocator) !?T {
            const sample = self.local.read(self.participant.gpa) orelse return null;
            defer self.participant.gpa.free(sample.payload);
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            return try cdr.decodeAlloc(&dec, T, gpa);
        }

        /// Take the oldest queued sample for a keyed instance.
        pub fn takeInstance(self: *Self, value: *T, handle: [16]u8) !bool {
            const sample = self.local.takeInstance(self.participant.gpa, handle) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            value.* = try dec.read(T);
            return true;
        }

        /// Read the oldest unread sample for a keyed instance without removing
        /// it from the queue.
        pub fn readInstance(self: *Self, value: *T, handle: [16]u8) !bool {
            const sample = self.local.readInstance(self.participant.gpa, handle) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            value.* = try dec.read(T);
            return true;
        }

        /// Take the next sample whose instance differs from `previous`.
        pub fn takeNextInstance(self: *Self, value: *T, previous: ?[16]u8) !bool {
            const sample = self.local.takeNextInstance(self.participant.gpa, previous) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            value.* = try dec.read(T);
            return true;
        }

        /// Read the next unread sample whose instance differs from `previous`.
        pub fn readNextInstance(self: *Self, value: *T, previous: ?[16]u8) !bool {
            const sample = self.local.readNextInstance(self.participant.gpa, previous) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            value.* = try dec.read(T);
            return true;
        }

        /// DDS `take_next_instance_w_condition`.
        pub fn takeNextInstanceWithCondition(
            self: *Self,
            value: *T,
            previous: ?[16]u8,
            condition: *QueryCondition(T),
        ) !bool {
            const sample = self.local.takeNextInstanceWithCondition(
                self.participant.gpa,
                previous,
                condition.conditionPtr(),
            ) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            value.* = try dec.read(T);
            return true;
        }

        /// DDS `read_next_instance_w_condition`.
        pub fn readNextInstanceWithCondition(
            self: *Self,
            value: *T,
            previous: ?[16]u8,
            condition: *QueryCondition(T),
        ) !bool {
            const sample = self.local.readNextInstanceWithCondition(
                self.participant.gpa,
                previous,
                condition.conditionPtr(),
            ) orelse return false;
            defer self.participant.gpa.free(sample.payload);
            const hdr = try cdr.parseEncapsulation(sample.payload);
            var dec = cdr.Decoder.initWithVersion(
                sample.payload[cdr.ENCAPSULATION_SIZE..],
                hdr.representation.endian(),
                hdr.representation.version(),
            );
            dec.collection_profile = self.local.collection_profile;
            value.* = try dec.read(T);
            return true;
        }

        pub fn matchedCount(self: *Self) usize {
            self.participant.mutex.lock();
            defer self.participant.mutex.unlock();
            return self.local.matched.items.len;
        }

        /// DDS `get_matched_publications`: GUIDs of matched remote writers.
        /// Release the returned slice with the allocator used to create it.
        pub fn matchedPublicationGuids(self: *Self, gpa: std.mem.Allocator) ![]types.Guid {
            return self.local.matchedPublicationGuids(gpa);
        }

        /// Discovered data for every matched remote writer. Release with
        /// `Participant.freeEndpointSnapshot`.
        pub fn matchedPublications(self: *Self, gpa: std.mem.Allocator) ![]participant_mod.RemoteEndpointInfo {
            return self.participant.matchedPublicationInfos(self.local, gpa);
        }

        /// DDS `get_matched_publication_data` for a matched remote writer.
        /// Returns null when the GUID is not in the current match set.
        /// Release with `Participant.freeEndpointInfo`.
        pub fn getMatchedPublicationData(
            self: *Self,
            gpa: std.mem.Allocator,
            guid: types.Guid,
        ) !?participant_mod.RemoteEndpointInfo {
            return self.participant.matchedPublicationInfo(self.local, gpa, guid);
        }

        /// DDS `get_subscription_matched_status`.
        pub fn getSubscriptionMatchedStatus(self: *Self) status_mod.MatchedStatus {
            return self.local.getSubscriptionMatchedStatus();
        }

        /// DDS `get_requested_deadline_missed_status`.
        pub fn getRequestedDeadlineMissedStatus(self: *Self) status_mod.DeadlineMissedStatus {
            return self.local.getRequestedDeadlineMissedStatus();
        }

        /// DDS `get_requested_incompatible_qos_status`.
        pub fn getRequestedIncompatibleQosStatus(self: *Self) status_mod.IncompatibleQosStatus {
            return self.local.getRequestedIncompatibleQosStatus();
        }

        /// DDS `get_liveliness_changed_status`.
        pub fn getLivelinessChangedStatus(self: *Self) status_mod.LivelinessChangedStatus {
            return self.local.getLivelinessChangedStatus();
        }

        /// DDS `get_sample_rejected_status`.
        pub fn getSampleRejectedStatus(self: *Self) status_mod.SampleRejectedStatus {
            return self.local.getSampleRejectedStatus();
        }

        /// DDS `get_sample_lost_status`.
        pub fn getSampleLostStatus(self: *Self) status_mod.CountStatus {
            return self.local.getSampleLostStatus();
        }

        /// DDS `get_datareader_cache_status`.
        pub fn getDataReaderCacheStatus(self: *Self) status_mod.DataReaderCacheStatus {
            return self.local.getDataReaderCacheStatus();
        }

        /// Block until every matched durable writer replayed its history.
        pub fn waitForHistoricalData(self: *Self, timeout_ms: i32) bool {
            return self.local.waitForHistoricalData(timeout_ms);
        }

        pub fn instanceHandle(self: *Self) [16]u8 {
            return self.local.instanceHandle();
        }

        pub fn enable(self: *Self) !void {
            return self.local.enable();
        }

        /// Create a query condition that triggers when a queued sample
        /// satisfies the SQL-like expression. Keep the returned object alive
        /// while it is registered in a WaitSet.
        pub fn createQueryCondition(self: *Self, expression: []const u8) !QueryCondition(T) {
            return QueryCondition(T).init(self.local, self.participant.gpa, expression);
        }

        /// Create a query condition with `%0`..`%9` replaced by `params`.
        pub fn createQueryConditionWithParams(
            self: *Self,
            expression: []const u8,
            params: []const []const u8,
        ) !QueryCondition(T) {
            return QueryCondition(T).initWithParams(self.local, self.participant.gpa, expression, params);
        }

        /// Create a ReadCondition with explicit DDS state masks.
        pub fn createReadCondition(
            self: *Self,
            sample_states: u8,
            view_states: u8,
            instance_states: u8,
        ) waitset_mod.ReadCondition {
            return waitset_mod.ReadCondition.initWithMasks(self.local, sample_states, view_states, instance_states);
        }
    };
}

/// A content-filter expression evaluated against queued samples, usable as a
/// WaitSet condition. The reader itself stays unfiltered; only the condition
/// filters.
pub fn QueryCondition(comptime T: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        compiled: *filter_mod.Expression(T),
        condition: waitset_mod.QueryCondition,

        pub fn init(reader: *participant_mod.LocalReader, gpa: std.mem.Allocator, expression: []const u8) !Self {
            const compiled = try gpa.create(filter_mod.Expression(T));
            compiled.* = filter_mod.Expression(T).init(gpa, expression) catch |err| {
                gpa.destroy(compiled);
                return err;
            };
            compiled.collection_profile = reader.collection_profile;
            return .{
                .gpa = gpa,
                .compiled = compiled,
                .condition = .{
                    .reader = reader,
                    .context = compiled,
                    .predicate = predicate,
                },
            };
        }

        /// Like `init`, with `%0`..`%9` replaced by `params`.
        pub fn initWithParams(
            reader: *participant_mod.LocalReader,
            gpa: std.mem.Allocator,
            expression: []const u8,
            params: []const []const u8,
        ) !Self {
            const compiled = try gpa.create(filter_mod.Expression(T));
            compiled.* = filter_mod.Expression(T).initWithParams(gpa, expression, params) catch |err| {
                gpa.destroy(compiled);
                return err;
            };
            compiled.collection_profile = reader.collection_profile;
            return .{
                .gpa = gpa,
                .compiled = compiled,
                .condition = .{
                    .reader = reader,
                    .context = compiled,
                    .predicate = predicate,
                },
            };
        }

        fn predicate(context: ?*anyopaque, payload: []const u8) bool {
            const compiled: *filter_mod.Expression(T) = @ptrCast(@alignCast(context.?));
            return compiled.matchesPayload(payload);
        }

        pub fn deinit(self: *Self) void {
            self.compiled.deinit();
            self.gpa.destroy(self.compiled);
        }

        /// DDS `get_sample_state_mask`, `get_view_state_mask` and
        /// `get_instance_state_mask`.
        pub fn getSampleStateMask(self: *const Self) u8 {
            return self.condition.sample_states;
        }

        pub fn getViewStateMask(self: *const Self) u8 {
            return self.condition.view_states;
        }

        pub fn getInstanceStateMask(self: *const Self) u8 {
            return self.condition.instance_states;
        }

        /// Update the DDS state masks used by this condition.
        pub fn setStateMasks(self: *Self, sample: u8, view: u8, instance: u8) void {
            self.condition.sample_states = sample;
            self.condition.view_states = view;
            self.condition.instance_states = instance;
        }

        /// DDS `get_query_expression`.
        pub fn getQueryExpression(self: *const Self) []const u8 {
            return self.compiled.sourceText();
        }

        /// DDS `get_query_parameters`.
        pub fn getQueryParameters(self: *const Self) []const []const u8 {
            return self.compiled.parameters();
        }

        /// DDS `set_query_parameters`: rebuild the compiled predicate and
        /// point the waitset condition at it. On error the previous
        /// expression is kept.
        pub fn setQueryParameters(self: *Self, params: []const []const u8) !void {
            const replacement = try self.gpa.create(filter_mod.Expression(T));
            replacement.* = filter_mod.Expression(T).initWithParams(self.gpa, self.compiled.sourceText(), params) catch |err| {
                self.gpa.destroy(replacement);
                return err;
            };
            replacement.collection_profile = self.compiled.collection_profile;
            const previous = self.compiled;
            self.compiled = replacement;
            self.condition.context = replacement;
            previous.deinit();
            self.gpa.destroy(previous);
        }

        pub fn conditionPtr(self: *Self) *waitset_mod.QueryCondition {
            return &self.condition;
        }
    };
}

/// Typed DataWriter for a keyed topic. `key_fields` lists the key members of
/// `T`; `writeKeyed` computes the DDS KeyHash (also the instance handle) and
/// attaches it as inline QoS.
pub fn KeyedWriter(comptime T: type, comptime key_fields: []const []const u8) type {
    comptime key_mod.validate(T, key_fields);
    return struct {
        const Self = @This();
        /// Upper bound on cached instance keys so a high-cardinality writer
        /// cannot grow without limit.
        const MAX_CACHED_KEYS = 4096;

        writer: Writer(T),
        /// Serialized key bytes for handles this writer has produced, used by
        /// `getKeyValue`.
        key_bytes: std.AutoHashMapUnmanaged([16]u8, []u8) = .empty,

        pub fn init(
            participant: *participant_mod.Participant,
            topic_name: []const u8,
            type_name: []const u8,
            options: participant_mod.WriterOptions,
        ) !Self {
            var opts = options;
            opts.with_key = true;
            return .{ .writer = try Writer(T).initWithKeyFields(participant, topic_name, type_name, opts, key_fields) };
        }

        pub fn deinit(self: *Self) void {
            const gpa = self.writer.participant.gpa;
            var it = self.key_bytes.valueIterator();
            while (it.next()) |bytes| gpa.free(bytes.*);
            self.key_bytes.deinit(gpa);
            self.writer.deinit();
        }

        /// Serialize the key, remember it for `getKeyValue`, and return the
        /// instance handle.
        fn rememberKey(self: *Self, value: T) ![16]u8 {
            const gpa = self.writer.participant.gpa;
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(gpa);
            try key_mod.serializeKey(T, key_fields, value, gpa, &buf);
            const handle = key_mod.hashBytes(buf.items);
            if (!self.key_bytes.contains(handle) and self.key_bytes.count() < MAX_CACHED_KEYS) {
                const owned = gpa.dupe(u8, buf.items) catch return handle;
                self.key_bytes.put(gpa, handle, owned) catch {
                    gpa.free(owned);
                    return handle;
                };
            }
            return handle;
        }

        /// Write a sample without an inline key hash; the payload still
        /// contains the key fields. The key is computed locally so DEADLINE
        /// is tracked per instance and getKeyValue covers the instance.
        fn writeData(
            self: *Self,
            value: T,
            key: bool,
            params: ?participant_mod.WriteParams,
        ) !void {
            const payload = try self.writer.serialize(value);
            const key_hash = try self.rememberKey(value);
            var info_buf: std.ArrayList(u8) = .empty;
            defer info_buf.deinit(self.writer.participant.gpa);
            if (try self.writer.filterInfoFor(value, &info_buf)) {
                if (key) {
                    try self.writer.local.writeKeyedWithFilterInfo(payload, key_hash, info_buf.items, params orelse .{});
                } else {
                    try self.writer.local.writeTrackedWithFilterInfo(payload, key_hash, info_buf.items, params orelse .{});
                }
                return;
            }
            if (key) {
                if (params) |p| {
                    try self.writer.local.writeKeyedWithParams(payload, key_hash, p);
                } else {
                    try self.writer.local.writeKeyed(payload, key_hash);
                }
            } else {
                try self.writer.local.writeWithKeyHash(payload, key_hash);
            }
        }

        pub fn write(self: *Self, value: T) !void {
            try self.writeData(value, false, null);
        }

        /// Write a sample and attach its computed KeyHash inline.
        pub fn writeKeyed(self: *Self, value: T) !void {
            try self.writeData(value, true, null);
        }

        /// Keyed write with explicit RTPS parameters (related sample identity
        /// and/or source timestamp).
        pub fn writeKeyedWithParams(self: *Self, value: T, params: participant_mod.WriteParams) !void {
            try self.writeData(value, true, params);
        }

        /// DDS `write_w_timestamp` for a keyed sample.
        pub fn writeKeyedAt(self: *Self, value: T, timestamp: types.Timestamp) !void {
            const previous = self.writer.local.sourceTimestamp();
            self.writer.local.setSourceTimestamp(timestamp);
            defer self.writer.local.setSourceTimestamp(previous);
            try self.writeKeyed(value);
        }

        /// Compute the instance handle for a value without writing it.
        pub fn keyHash(self: *Self, value: T) ![16]u8 {
            return key_mod.hash(T, key_fields, value, self.writer.participant.gpa);
        }

        /// DDS `lookup_instance`: return the instance handle for a key value.
        pub fn lookupInstance(self: *Self, value: T) ![16]u8 {
            return self.rememberKey(value);
        }

        /// DDS `register_instance`: register the key value and return its
        /// instance handle.
        pub fn registerInstance(self: *Self, value: T) ![16]u8 {
            return self.rememberKey(value);
        }

        /// DDS `get_key_value`: decode the key of a handle previously produced
        /// by this writer. Non-key members are zeroed. Variable-length key
        /// fields are owned; release the result with
        /// `cdr.freeDecoded(T, &value, gpa)`.
        pub fn getKeyValue(self: *Self, handle: [16]u8) !?T {
            const bytes = self.key_bytes.get(handle) orelse return null;
            return try key_mod.deserializeKeyAlloc(T, key_fields, bytes, self.writer.participant.gpa);
        }

        /// Dispose the instance identified by the value's key. The payload is
        /// the big-endian CDR serialized key, as required for DATA with K=1.
        pub fn dispose(self: *Self, value: T) !void {
            const participant = self.writer.participant;
            var key_buf: std.ArrayList(u8) = .empty;
            defer key_buf.deinit(participant.gpa);
            try key_mod.serializeKey(T, key_fields, value, participant.gpa, &key_buf);
            const key_hash = try self.rememberKey(value);
            try self.writer.local.writeDispose(key_buf.items, key_hash);
        }

        /// DDS `dispose_w_timestamp`: dispose with an explicit source timestamp.
        pub fn disposeAt(self: *Self, value: T, timestamp: types.Timestamp) !void {
            const previous = self.writer.local.sourceTimestamp();
            self.writer.local.setSourceTimestamp(timestamp);
            defer self.writer.local.setSourceTimestamp(previous);
            try self.dispose(value);
        }

        /// DDS `unregister_w_timestamp`: unregister with an explicit source
        /// timestamp.
        pub fn unregisterAt(self: *Self, value: T, timestamp: types.Timestamp) !void {
            const previous = self.writer.local.sourceTimestamp();
            self.writer.local.setSourceTimestamp(timestamp);
            defer self.writer.local.setSourceTimestamp(previous);
            try self.unregister(value);
        }

        /// Unregister the instance identified by the value's key. With the
        /// default WRITER_DATA_LIFECYCLE QoS the instance is disposed first.
        pub fn unregister(self: *Self, value: T) !void {
            const participant = self.writer.participant;
            var key_buf: std.ArrayList(u8) = .empty;
            defer key_buf.deinit(participant.gpa);
            try key_mod.serializeKey(T, key_fields, value, participant.gpa, &key_buf);
            const key_hash = try self.rememberKey(value);
            if (self.writer.local.qos.writer_data_lifecycle.autodispose_unregistered_instances) {
                try self.writer.local.writeDispose(key_buf.items, key_hash);
            }
            try self.writer.local.writeUnregister(key_buf.items, key_hash);
        }

        pub fn matchedCount(self: *Self) usize {
            return self.writer.matchedCount();
        }

        pub fn assertLiveliness(self: *Self) !void {
            return self.writer.local.assertLiveliness();
        }

        pub fn waitForAcknowledgments(self: *Self, timeout_ms: i32) !bool {
            return self.writer.local.waitForAcknowledgments(timeout_ms);
        }

        pub fn instanceHandle(self: *Self) [16]u8 {
            return self.writer.local.instanceHandle();
        }

        pub fn enable(self: *Self) !void {
            return self.writer.local.enable();
        }

        pub fn local(self: *Self) *participant_mod.LocalWriter {
            return self.writer.local;
        }
    };
}
