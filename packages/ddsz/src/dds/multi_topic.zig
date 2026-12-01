//! DDS MultiTopic entities: join selected fields from multiple dynamic topics.
//!
//! Supported subscription-expression subset:
//!
//!   SELECT field[, field...] FROM topic[, topic...] WHERE topic.field = topic.field
//!
//! Fields may be qualified as `topic.field` or unqualified when unambiguous.
//! The join is an inner latest-value join over exactly two sources: the most
//! recent sample per join key from each source is combined whenever a new
//! matching sample arrives. Source topics are read with runtime DynamicData
//! readers, so their descriptors must be supplied by the application.

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("../rtps/types.zig");
const transport = @import("../transport/socket.zig");
const dynamic_data = @import("dynamic_data.zig");
const participant_mod = @import("participant.zig");

pub const Error = error{
    InvalidExpression,
    UnknownTopic,
    UnknownField,
    TypeMismatch,
    TopicInUse,
} || dynamic_data.Error || participant_mod.Error;

pub const Source = struct {
    topic_name: []const u8,
    type_name: []const u8,
    type: *const dynamic_data.DynamicType,
};

pub const FieldRef = struct {
    source: usize,
    member: usize,
};

const RawField = struct {
    qualifier: ?[]const u8 = null,
    name: []const u8,
};

const RawJoinPair = struct {
    left: RawField,
    right: RawField,
};

const Cursor = struct {
    text: []const u8,
    pos: usize = 0,

    fn skipSpace(self: *Cursor) void {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    }

    fn atEnd(self: *Cursor) bool {
        self.skipSpace();
        return self.pos >= self.text.len;
    }

    fn word(self: *Cursor) ?[]const u8 {
        self.skipSpace();
        const start = self.pos;
        while (self.pos < self.text.len) {
            const c = self.text[self.pos];
            if (std.ascii.isWhitespace(c) or c == '.' or c == ',' or c == '=') break;
            self.pos += 1;
        }
        if (self.pos == start) return null;
        return self.text[start..self.pos];
    }

    fn punctuation(self: *Cursor, c: u8) bool {
        self.skipSpace();
        if (self.pos < self.text.len and self.text[self.pos] == c) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn keyword(self: *Cursor, kw: []const u8) bool {
        self.skipSpace();
        if (self.pos + kw.len > self.text.len) return false;
        if (!std.ascii.eqlIgnoreCase(self.text[self.pos .. self.pos + kw.len], kw)) return false;
        const next = self.pos + kw.len;
        if (next < self.text.len) {
            const c = self.text[next];
            if (!std.ascii.isWhitespace(c) and c != '.' and c != ',' and c != '=') return false;
        }
        self.pos = next;
        return true;
    }
};

fn parseField(cursor: *Cursor) ?RawField {
    const first = cursor.word() orelse return null;
    if (cursor.punctuation('.')) {
        const second = cursor.word() orelse return null;
        return .{ .qualifier = first, .name = second };
    }
    return .{ .name = first };
}

fn expandParameters(
    gpa: std.mem.Allocator,
    text: []const u8,
    params: []const []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '%' and i + 1 < text.len and text[i + 1] >= '0' and text[i + 1] <= '9') {
            const index: usize = text[i + 1] - '0';
            if (index >= params.len) return error.InvalidExpression;
            try out.appendSlice(gpa, params[index]);
            i += 2;
        } else {
            try out.append(gpa, text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

fn typeCompatible(a: *const dynamic_data.DynamicType, b: *const dynamic_data.DynamicType) bool {
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        .struct_type, .enum_type, .union_type => std.mem.eql(u8, a.name, b.name),
        .sequence, .array => typeCompatible(a.element_type.?, b.element_type.?) and
            a.bound == b.bound and a.length == b.length,
        .map_type => a.map_bound == b.map_bound and
            typeCompatible(a.key_type.?, b.key_type.?) and
            typeCompatible(a.value_type.?, b.value_type.?),
        else => true,
    };
}

fn findSource(sources: []const Source, name: []const u8) ?usize {
    for (sources, 0..) |source, index| {
        if (std.mem.eql(u8, source.topic_name, name)) return index;
    }
    return null;
}

fn resolveField(
    raw: RawField,
    sources: []const Source,
) Error!FieldRef {
    if (raw.qualifier) |qualifier| {
        const source_index = findSource(sources, qualifier) orelse return error.UnknownTopic;
        const member_index = sources[source_index].type.memberIndex(raw.name) orelse
            return error.UnknownField;
        return .{ .source = source_index, .member = member_index };
    }
    var found: ?FieldRef = null;
    for (sources, 0..) |source, source_index| {
        if (source.type.memberIndex(raw.name)) |member_index| {
            if (found != null) return error.UnknownField;
            found = .{ .source = source_index, .member = member_index };
        }
    }
    return found orelse error.UnknownField;
}

const JoinPair = struct {
    left: FieldRef,
    right: FieldRef,
};

const Parsed = struct {
    sources: []Source,
    owned_topic_names: [][]u8,
    owned_type_names: [][]u8,
    selected: []FieldRef,
    join_pairs: []JoinPair,
    /// Join member index per source; every source participates in the join.
    join_members: []usize,

    fn deinit(self: *Parsed, gpa: std.mem.Allocator) void {
        for (self.owned_topic_names) |name| gpa.free(name);
        for (self.owned_type_names) |name| gpa.free(name);
        if (self.owned_topic_names.len != 0) gpa.free(self.owned_topic_names);
        if (self.owned_type_names.len != 0) gpa.free(self.owned_type_names);
        if (self.sources.len != 0) gpa.free(self.sources);
        if (self.selected.len != 0) gpa.free(self.selected);
        if (self.join_pairs.len != 0) gpa.free(self.join_pairs);
        if (self.join_members.len != 0) gpa.free(self.join_members);
    }
};

fn parseExpression(
    gpa: std.mem.Allocator,
    expression: []const u8,
    parameters: []const []const u8,
    sources: []const Source,
    result_type: *const dynamic_data.DynamicType,
) Error!Parsed {
    if (sources.len < 2) return error.InvalidExpression;
    if (result_type.kind != .struct_type) return error.TypeMismatch;
    const expanded = expandParameters(gpa, expression, parameters) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidExpression,
    };
    defer gpa.free(expanded);

    var cursor = Cursor{ .text = expanded };
    if (!cursor.keyword("SELECT")) return error.InvalidExpression;

    var raw_fields: std.ArrayListUnmanaged(RawField) = .empty;
    defer raw_fields.deinit(gpa);
    while (true) {
        const field = parseField(&cursor) orelse return error.InvalidExpression;
        try raw_fields.append(gpa, field);
        if (!cursor.punctuation(',')) break;
    }
    if (!cursor.keyword("FROM")) return error.InvalidExpression;

    var topic_names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer topic_names.deinit(gpa);
    while (true) {
        const name = cursor.word() orelse return error.InvalidExpression;
        try topic_names.append(gpa, name);
        if (!cursor.punctuation(',')) break;
    }
    if (!cursor.keyword("WHERE")) return error.InvalidExpression;
    var raw_pairs: std.ArrayListUnmanaged(RawJoinPair) = .empty;
    defer raw_pairs.deinit(gpa);
    while (true) {
        const raw_left = parseField(&cursor) orelse return error.InvalidExpression;
        if (!cursor.punctuation('=')) return error.InvalidExpression;
        const raw_right = parseField(&cursor) orelse return error.InvalidExpression;
        try raw_pairs.append(gpa, .{ .left = raw_left, .right = raw_right });
        if (!cursor.keyword("AND")) break;
    }
    if (!cursor.atEnd()) return error.InvalidExpression;

    if (topic_names.items.len != sources.len) return error.InvalidExpression;
    var parsed = Parsed{
        .sources = try gpa.alloc(Source, sources.len),
        .owned_topic_names = try gpa.alloc([]u8, sources.len),
        .owned_type_names = try gpa.alloc([]u8, sources.len),
        .selected = try gpa.alloc(FieldRef, raw_fields.items.len),
        .join_pairs = try gpa.alloc(JoinPair, raw_pairs.items.len),
        .join_members = try gpa.alloc(usize, sources.len),
    };
    errdefer parsed.deinit(gpa);
    for (parsed.owned_topic_names) |*name| name.* = &.{};
    for (parsed.owned_type_names) |*name| name.* = &.{};

    // Resolve the FROM order against the provided source descriptors.
    for (topic_names.items, 0..) |name, index| {
        const source_index = findSource(sources, name) orelse return error.UnknownTopic;
        for (topic_names.items[0..index]) |previous| {
            if (std.mem.eql(u8, previous, name)) return error.InvalidExpression;
        }
        const source = sources[source_index];
        parsed.owned_topic_names[index] = try gpa.dupe(u8, source.topic_name);
        parsed.owned_type_names[index] = try gpa.dupe(u8, source.type_name);
        parsed.sources[index] = .{
            .topic_name = parsed.owned_topic_names[index],
            .type_name = parsed.owned_type_names[index],
            .type = source.type,
        };
    }

    for (raw_fields.items, 0..) |raw, index| {
        parsed.selected[index] = try resolveField(raw, parsed.sources);
    }
    if (parsed.selected.len != result_type.members.len) return error.TypeMismatch;
    for (parsed.selected, result_type.members) |ref, member| {
        const source_type = parsed.sources[ref.source].type.members[ref.member].type;
        if (!typeCompatible(source_type, member.type)) return error.TypeMismatch;
    }

    // Every source joins through one member. The first equality seeds the
    // equivalence class; each following equality must connect a new source to
    // a member already in the class. This accepts
    //   WHERE a.id = b.id AND a.id = c.id
    // as well as chained forms such as
    //   WHERE a.id = b.id AND b.id = c.id
    for (parsed.join_members) |*member| member.* = std.math.maxInt(usize);
    for (raw_pairs.items, 0..) |raw, index| {
        const left = try resolveField(raw.left, parsed.sources);
        const right = try resolveField(raw.right, parsed.sources);
        if (left.source == right.source) return error.InvalidExpression;
        const left_type = parsed.sources[left.source].type.members[left.member].type;
        const right_type = parsed.sources[right.source].type.members[right.member].type;
        if (!typeCompatible(left_type, right_type)) return error.TypeMismatch;
        parsed.join_pairs[index] = .{ .left = left, .right = right };
        const left_known = parsed.join_members[left.source] != std.math.maxInt(usize);
        const right_known = parsed.join_members[right.source] != std.math.maxInt(usize);
        if (left_known and parsed.join_members[left.source] != left.member) return error.InvalidExpression;
        if (right_known and parsed.join_members[right.source] != right.member) return error.InvalidExpression;
        if (!left_known and !right_known and index != 0) return error.InvalidExpression;
        if (!left_known) parsed.join_members[left.source] = left.member;
        if (!right_known) parsed.join_members[right.source] = right.member;
    }
    for (parsed.join_members) |member| {
        if (member == std.math.maxInt(usize)) return error.InvalidExpression;
    }
    return parsed;
}

pub const MultiTopic = struct {
    participant: *participant_mod.Participant,
    name: []u8,
    type_name: []u8,
    /// DDS instance handle.
    handle: [16]u8 = [_]u8{0} ** 16,
    expression: []u8,
    parameters: [][]u8 = &.{},
    sources: []Source = &.{},
    owned_topic_names: [][]u8 = &.{},
    owned_type_names: [][]u8 = &.{},
    selected: []FieldRef = &.{},
    join_pairs: []JoinPair = &.{},
    join_members: []usize = &.{},
    result_type: *const dynamic_data.DynamicType,
    users: usize = 0,
    readers: std.ArrayListUnmanaged(*Reader) = .empty,

    pub fn init(
        participant: *participant_mod.Participant,
        name: []const u8,
        type_name: []const u8,
        expression: []const u8,
        parameters: []const []const u8,
        sources: []const Source,
        result_type: *const dynamic_data.DynamicType,
    ) Error!*MultiTopic {
        if (name.len == 0 or type_name.len == 0 or expression.len == 0) return error.InvalidExpression;
        var parsed = try parseExpression(participant.gpa, expression, parameters, sources, result_type);
        errdefer parsed.deinit(participant.gpa);

        const gpa = participant.gpa;
        const self = try gpa.create(MultiTopic);
        errdefer gpa.destroy(self);
        const name_copy = try gpa.dupe(u8, name);
        errdefer gpa.free(name_copy);
        const type_name_copy = try gpa.dupe(u8, type_name);
        errdefer gpa.free(type_name_copy);
        const expression_copy = try gpa.dupe(u8, expression);
        errdefer gpa.free(expression_copy);
        const parameter_copies = try gpa.alloc([]u8, parameters.len);
        var filled: usize = 0;
        errdefer {
            for (parameter_copies[0..filled]) |parameter| gpa.free(parameter);
            if (parameter_copies.len != 0) gpa.free(parameter_copies);
        }
        while (filled < parameters.len) : (filled += 1) {
            parameter_copies[filled] = try gpa.dupe(u8, parameters[filled]);
        }
        self.* = .{
            .participant = participant,
            .name = name_copy,
            .type_name = type_name_copy,
            .expression = expression_copy,
            .parameters = parameter_copies,
            .sources = parsed.sources,
            .owned_topic_names = parsed.owned_topic_names,
            .owned_type_names = parsed.owned_type_names,
            .selected = parsed.selected,
            .join_pairs = parsed.join_pairs,
            .join_members = parsed.join_members,
            .result_type = result_type,
        };
        // Ownership moved into the MultiTopic.
        parsed.sources = &.{};
        parsed.owned_topic_names = &.{};
        parsed.owned_type_names = &.{};
        parsed.selected = &.{};
        parsed.join_pairs = &.{};
        parsed.join_members = &.{};
        return self;
    }

    pub fn deinit(self: *MultiTopic, gpa: std.mem.Allocator) void {
        for (self.parameters) |parameter| gpa.free(parameter);
        if (self.parameters.len != 0) gpa.free(self.parameters);
        for (self.owned_topic_names) |name| gpa.free(name);
        for (self.owned_type_names) |name| gpa.free(name);
        if (self.owned_topic_names.len != 0) gpa.free(self.owned_topic_names);
        if (self.owned_type_names.len != 0) gpa.free(self.owned_type_names);
        if (self.sources.len != 0) gpa.free(self.sources);
        if (self.selected.len != 0) gpa.free(self.selected);
        if (self.join_pairs.len != 0) gpa.free(self.join_pairs);
        if (self.join_members.len != 0) gpa.free(self.join_members);
        self.readers.deinit(gpa);
        gpa.free(self.expression);
        gpa.free(self.type_name);
        gpa.free(self.name);
        gpa.destroy(self);
    }

    pub fn getName(self: *const MultiTopic) []const u8 {
        return self.name;
    }

    pub fn getTypeName(self: *const MultiTopic) []const u8 {
        return self.type_name;
    }

    pub fn getParticipant(self: *const MultiTopic) *participant_mod.Participant {
        return self.participant;
    }

    pub fn getSubscriptionExpression(self: *const MultiTopic) []const u8 {
        return self.expression;
    }

    pub fn getExpressionParameters(self: *const MultiTopic) []const []const u8 {
        return self.parameters;
    }

    pub fn getResultType(self: *const MultiTopic) *const dynamic_data.DynamicType {
        return self.result_type;
    }

    /// Create a reader that joins the source topics.
    pub fn createReader(
        self: *MultiTopic,
        options: participant_mod.ReaderOptions,
    ) Error!*Reader {
        return Reader.init(self, options);
    }
};

fn isNone(value: dynamic_data.Value) bool {
    return switch (value) {
        .none => true,
        else => false,
    };
}

fn unionMember(
    dynamic_type: *const dynamic_data.DynamicType,
    discriminator: i64,
) ?dynamic_data.Member {
    for (dynamic_type.union_cases) |case| {
        for (case.labels) |label| {
            if (label == discriminator) return case.member;
        }
    }
    return dynamic_type.default_member;
}

fn deepCopyValue(
    alloc: std.mem.Allocator,
    dynamic_type: *const dynamic_data.DynamicType,
    value: dynamic_data.Value,
) !dynamic_data.Value {
    return switch (dynamic_type.kind) {
        .boolean => .{ .boolean = value.boolean },
        .int8, .int16, .int32, .int64 => .{ .int = value.int },
        .uint8, .uint16, .uint32, .uint64 => .{ .uint = value.uint },
        .float32, .float64 => .{ .float = value.float },
        .float128 => .{ .float128 = value.float128 },
        .string => .{ .string = try alloc.dupe(u8, value.string) },
        .wchar => .{ .wchar = value.wchar },
        .wstring => .{ .wstring = try alloc.dupe(u16, value.wstring) },
        .enum_type => .{ .enum_value = value.enum_value },
        .sequence => blk: {
            const element_type = dynamic_type.element_type orelse return error.TypeMismatch;
            const values = try alloc.alloc(dynamic_data.Value, value.sequence.len);
            for (values, value.sequence) |*out, in| {
                out.* = try deepCopyValue(alloc, element_type, in);
            }
            break :blk .{ .sequence = values };
        },
        .array => blk: {
            const element_type = dynamic_type.element_type orelse return error.TypeMismatch;
            if (value.array_value.len != dynamic_type.length) return error.TypeMismatch;
            const values = try alloc.alloc(dynamic_data.Value, value.array_value.len);
            for (values, value.array_value) |*out, in| {
                out.* = try deepCopyValue(alloc, element_type, in);
            }
            break :blk .{ .array_value = values };
        },
        .map_type => blk: {
            const key_type = dynamic_type.key_type orelse return error.TypeMismatch;
            const value_type = dynamic_type.value_type orelse return error.TypeMismatch;
            const entries = try alloc.alloc(dynamic_data.MapEntry, value.map_value.len);
            for (entries, value.map_value) |*out, in| {
                out.key = try deepCopyValue(alloc, key_type, in.key);
                out.value = try deepCopyValue(alloc, value_type, in.value);
            }
            break :blk .{ .map_value = entries };
        },
        .union_type => blk: {
            const member = unionMember(dynamic_type, value.union_value.discriminator) orelse
                return error.TypeMismatch;
            const payload = try alloc.create(dynamic_data.Value);
            payload.* = try deepCopyValue(alloc, member.type, value.union_value.value.*);
            break :blk .{ .union_value = .{
                .discriminator = value.union_value.discriminator,
                .value = payload,
            } };
        },
        .struct_type => blk: {
            if (value.struct_value.len != dynamic_type.members.len) return error.TypeMismatch;
            const values = try alloc.alloc(dynamic_data.Value, dynamic_type.members.len);
            for (dynamic_type.members, value.struct_value, 0..) |member, in, index| {
                values[index] = if (member.optional and isNone(in))
                    .none
                else
                    try deepCopyValue(alloc, member.type, in);
            }
            break :blk .{ .struct_value = values };
        },
    };
}

fn serializeField(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    dynamic_type: *const dynamic_data.DynamicType,
    value: dynamic_data.Value,
) !void {
    out.clearRetainingCapacity();
    var enc = cdr.Encoder.init(gpa, out, .big);
    try dynamic_data.encodeValue(&enc, dynamic_type, value);
}

pub const Reader = struct {
    multi_topic: *MultiTopic,
    source_readers: []dynamic_data.Reader = &.{},
    latest: []std.StringHashMapUnmanaged(dynamic_data.Data) = &.{},
    pending: std.ArrayListUnmanaged(dynamic_data.Data) = .empty,
    attached: bool = false,

    fn init(multi_topic: *MultiTopic, options: participant_mod.ReaderOptions) Error!*Reader {
        const gpa = multi_topic.participant.gpa;
        const self = try gpa.create(Reader);
        errdefer gpa.destroy(self);
        const source_readers = try gpa.alloc(dynamic_data.Reader, multi_topic.sources.len);
        var initialized: usize = 0;
        errdefer {
            for (source_readers[0..initialized]) |*reader| reader.deinit();
            gpa.free(source_readers);
        }
        for (multi_topic.sources, 0..) |source, index| {
            source_readers[index] = try dynamic_data.Reader.init(
                multi_topic.participant,
                source.topic_name,
                source.type_name,
                source.type,
                options,
            );
            initialized += 1;
        }
        const latest = try gpa.alloc(std.StringHashMapUnmanaged(dynamic_data.Data), multi_topic.sources.len);
        errdefer gpa.free(latest);
        for (latest) |*map| map.* = .empty;
        self.* = .{
            .multi_topic = multi_topic,
            .source_readers = source_readers,
            .latest = latest,
        };
        const participant = multi_topic.participant;
        participant.mutex.lock();
        multi_topic.users += 1;
        multi_topic.readers.append(gpa, self) catch {
            multi_topic.users -= 1;
            participant.mutex.unlock();
            self.deinit();
            return error.OutOfMemory;
        };
        participant.mutex.unlock();
        self.attached = true;
        return self;
    }

    pub fn deinit(self: *Reader) void {
        const gpa = self.multi_topic.participant.gpa;
        if (self.attached) {
            const participant = self.multi_topic.participant;
            participant.mutex.lock();
            for (self.multi_topic.readers.items, 0..) |reader, index| {
                if (reader == self) {
                    _ = self.multi_topic.readers.swapRemove(index);
                    break;
                }
            }
            if (self.multi_topic.users > 0) self.multi_topic.users -= 1;
            participant.mutex.unlock();
            self.attached = false;
        }
        for (self.source_readers) |*reader| reader.deinit();
        if (self.source_readers.len != 0) gpa.free(self.source_readers);
        for (self.latest) |*map| {
            var value_it = map.valueIterator();
            while (value_it.next()) |data| data.deinit();
            var key_it = map.keyIterator();
            while (key_it.next()) |key| gpa.free(key.*);
            map.deinit(gpa);
        }
        if (self.latest.len != 0) gpa.free(self.latest);
        for (self.pending.items) |*data| data.deinit();
        self.pending.deinit(gpa);
        gpa.destroy(self);
    }

    fn joinField(self: *const Reader, source_index: usize) ?usize {
        if (source_index >= self.multi_topic.join_members.len) return null;
        return self.multi_topic.join_members[source_index];
    }

    fn buildResult(
        self: *Reader,
        gpa: std.mem.Allocator,
        key: []const u8,
        new_source: usize,
        new_data: *const dynamic_data.Data,
    ) !dynamic_data.Data {
        const multi_topic = self.multi_topic;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const values = try alloc.alloc(dynamic_data.Value, multi_topic.selected.len);
        var cached: dynamic_data.Data = undefined;
        for (multi_topic.selected, 0..) |ref, index| {
            const source_data = if (ref.source == new_source)
                new_data
            else blk: {
                cached = self.latest[ref.source].get(key).?;
                break :blk &cached;
            };
            const field_type = multi_topic.sources[ref.source].type.members[ref.member].type;
            values[index] = try deepCopyValue(alloc, field_type, source_data.values[ref.member]);
        }
        return .{ .arena = arena, .type = multi_topic.result_type, .values = values };
    }

    fn ingest(self: *Reader, source_index: usize, data_value: dynamic_data.Data) !void {
        var data = data_value;
        var moved = false;
        defer if (!moved) data.deinit();

        const multi_topic = self.multi_topic;
        const join_member = self.joinField(source_index) orelse return error.InvalidExpression;
        const join_type = multi_topic.sources[source_index].type.members[join_member].type;
        var key_buf: std.ArrayList(u8) = .empty;
        defer key_buf.deinit(multi_topic.participant.gpa);
        try serializeField(
            multi_topic.participant.gpa,
            &key_buf,
            join_type,
            data.values[join_member],
        );

        // The join produces a result once every other source has a latest
        // value for the same key.
        var join_ready = true;
        for (self.latest, 0..) |map, index| {
            if (index == source_index) continue;
            if (!map.contains(key_buf.items)) {
                join_ready = false;
                break;
            }
        }

        var result: ?dynamic_data.Data = null;
        if (join_ready) {
            result = try self.buildResult(
                multi_topic.participant.gpa,
                key_buf.items,
                source_index,
                &data,
            );
        }

        const owned_key = try multi_topic.participant.gpa.dupe(u8, key_buf.items);
        const gop = self.latest[source_index].getOrPut(multi_topic.participant.gpa, owned_key) catch |err| {
            multi_topic.participant.gpa.free(owned_key);
            return err;
        };
        if (gop.found_existing) {
            multi_topic.participant.gpa.free(owned_key);
            gop.value_ptr.deinit();
        }
        gop.value_ptr.* = data;
        moved = true;

        if (result) |*ready| {
            self.pending.append(multi_topic.participant.gpa, ready.*) catch |err| {
                ready.deinit();
                return err;
            };
            result = null;
        }
    }

    /// Poll the source readers and return the next joined sample. The caller
    /// must drive `participant.step()` (or the participant event loop) to
    /// receive source data.
    fn pollSources(self: *Reader) !void {
        const gpa = self.multi_topic.participant.gpa;
        for (self.source_readers, 0..) |*source_reader, source_index| {
            while (try source_reader.take(gpa)) |data| {
                try self.ingest(source_index, data);
            }
        }
    }

    pub fn take(self: *Reader, gpa: std.mem.Allocator) !?dynamic_data.Data {
        _ = gpa;
        if (self.pending.items.len > 0) return self.pending.orderedRemove(0);
        try self.pollSources();
        if (self.pending.items.len > 0) return self.pending.orderedRemove(0);
        return null;
    }

    /// Block until a joined sample is pending or the timeout expires. Drives
    /// the participant event loop when it is not running; with a running
    /// event loop it only polls and sleeps.
    pub fn waitForData(self: *Reader, timeout_ms: i32) bool {
        const infinite = timeout_ms < 0;
        const deadline = types.monotonicNanos() + @as(i64, timeout_ms) * std.time.ns_per_ms;
        const participant = self.multi_topic.participant;
        while (true) {
            self.pollSources() catch return false;
            if (self.pending.items.len > 0) return true;
            if (!infinite and types.monotonicNanos() >= deadline) return false;
            if (participant.thread == null) {
                participant.step(5) catch return false;
            } else {
                transport.sleepMs(5);
            }
        }
    }

    pub fn pendingCount(self: *const Reader) usize {
        return self.pending.items.len;
    }
};

const testing = std.testing;

test "multitopic expression parsing and joins" {
    const allocator = testing.allocator;
    var builder = dynamic_data.TypeBuilder.init(allocator);
    defer builder.deinit();
    const left_type = try builder.structType("MtLeft", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
        .{ .name = "name", .type = &dynamic_data.string_type },
    });
    const right_type = try builder.structType("MtRight", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
        .{ .name = "score", .type = &dynamic_data.uint32_type },
    });
    const result_type = try builder.structType("MtResult", &.{
        .{ .name = "name", .type = &dynamic_data.string_type },
        .{ .name = "score", .type = &dynamic_data.uint32_type },
    });
    const sources = [_]Source{
        .{ .topic_name = "mt/left", .type_name = "MtLeft", .type = left_type },
        .{ .topic_name = "mt/right", .type_name = "MtRight", .type = right_type },
    };
    var parsed = try parseExpression(
        allocator,
        "SELECT mt/left.name, mt/right.score FROM mt/left, mt/right WHERE mt/left.id = mt/right.id",
        &.{},
        &sources,
        result_type,
    );
    defer parsed.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), parsed.sources.len);
    try testing.expectEqual(@as(usize, 2), parsed.selected.len);
    try testing.expectEqual(@as(usize, 0), parsed.selected[0].source);
    try testing.expectEqual(@as(usize, 1), parsed.selected[0].member);
    try testing.expectEqual(@as(usize, 1), parsed.selected[1].source);
    try testing.expectEqual(@as(usize, 1), parsed.selected[1].member);
    try testing.expectEqual(@as(usize, 1), parsed.join_pairs.len);
    try testing.expectEqual(@as(usize, 0), parsed.join_members[0]);
    try testing.expectEqual(@as(usize, 0), parsed.join_members[1]);
}

test "multitopic rejects unknown fields and type mismatches" {
    const allocator = testing.allocator;
    var builder = dynamic_data.TypeBuilder.init(allocator);
    defer builder.deinit();
    const left_type = try builder.structType("MtLeft2", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
    });
    const right_type = try builder.structType("MtRight2", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
    });
    const result_type = try builder.structType("MtResult2", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
    });
    const sources = [_]Source{
        .{ .topic_name = "mt/a", .type_name = "MtLeft2", .type = left_type },
        .{ .topic_name = "mt/b", .type_name = "MtRight2", .type = right_type },
    };
    try testing.expectError(
        error.UnknownField,
        parseExpression(
            allocator,
            "SELECT mt/a.missing FROM mt/a, mt/b WHERE mt/a.id = mt/b.id",
            &.{},
            &sources,
            result_type,
        ),
    );
    try testing.expectError(
        error.TypeMismatch,
        parseExpression(
            allocator,
            "SELECT mt/a.id, mt/b.id FROM mt/a, mt/b WHERE mt/a.id = mt/b.id",
            &.{},
            &sources,
            result_type,
        ),
    );
}

test "multitopic parses three-source and chained joins" {
    const allocator = testing.allocator;
    var builder = dynamic_data.TypeBuilder.init(allocator);
    defer builder.deinit();
    const a_type = try builder.structType("MtA3", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
        .{ .name = "av", .type = &dynamic_data.uint32_type },
    });
    const b_type = try builder.structType("MtB3", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
        .{ .name = "bv", .type = &dynamic_data.uint32_type },
    });
    const c_type = try builder.structType("MtC3", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
        .{ .name = "cv", .type = &dynamic_data.uint32_type },
    });
    const d_type = try builder.structType("MtD3", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
    });
    const result_type = try builder.structType("MtResult3", &.{
        .{ .name = "av", .type = &dynamic_data.uint32_type },
        .{ .name = "bv", .type = &dynamic_data.uint32_type },
        .{ .name = "cv", .type = &dynamic_data.uint32_type },
    });
    const sources = [_]Source{
        .{ .topic_name = "mt/a", .type_name = "MtA3", .type = a_type },
        .{ .topic_name = "mt/b", .type_name = "MtB3", .type = b_type },
        .{ .topic_name = "mt/c", .type_name = "MtC3", .type = c_type },
    };

    var parsed = try parseExpression(
        allocator,
        "SELECT mt/a.av, mt/b.bv, mt/c.cv FROM mt/a, mt/b, mt/c WHERE mt/a.id = mt/b.id AND mt/a.id = mt/c.id",
        &.{},
        &sources,
        result_type,
    );
    defer parsed.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), parsed.join_pairs.len);
    try testing.expectEqual(@as(usize, 3), parsed.join_members.len);
    for (parsed.join_members) |member| try testing.expectEqual(@as(usize, 0), member);

    var chained = try parseExpression(
        allocator,
        "SELECT mt/a.av, mt/b.bv, mt/c.cv FROM mt/a, mt/b, mt/c WHERE mt/a.id = mt/b.id AND mt/b.id = mt/c.id",
        &.{},
        &sources,
        result_type,
    );
    defer chained.deinit(allocator);
    for (chained.join_members) |member| try testing.expectEqual(@as(usize, 0), member);

    const four_sources = sources ++ [_]Source{
        .{ .topic_name = "mt/d", .type_name = "MtD3", .type = d_type },
    };
    try testing.expectError(
        error.InvalidExpression,
        parseExpression(
            allocator,
            "SELECT mt/a.av, mt/b.bv, mt/c.cv FROM mt/a, mt/b, mt/c, mt/d WHERE mt/a.id = mt/b.id AND mt/c.id = mt/d.id",
            &.{},
            &four_sources,
            result_type,
        ),
    );
}

test "fuzz: random multitopic expressions do not panic" {
    const allocator = testing.allocator;
    var builder = dynamic_data.TypeBuilder.init(allocator);
    defer builder.deinit();
    const left = try builder.structType("FuzzMtLeft", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
        .{ .name = "value", .type = &dynamic_data.uint32_type },
    });
    const right = try builder.structType("FuzzMtRight", &.{
        .{ .name = "id", .type = &dynamic_data.uint32_type },
        .{ .name = "score", .type = &dynamic_data.uint32_type },
    });
    const result = try builder.structType("FuzzMtResult", &.{
        .{ .name = "value", .type = &dynamic_data.uint32_type },
        .{ .name = "score", .type = &dynamic_data.uint32_type },
    });
    const sources = [_]Source{
        .{ .topic_name = "fz/a", .type_name = "FuzzMtLeft", .type = left },
        .{ .topic_name = "fz/b", .type_name = "FuzzMtRight", .type = right },
    };
    const alphabet = "SELECTFROMWHEREabc./,=ANDOR()%0123456789 '\"\t\n";
    var prng = std.Random.DefaultPrng.init(0x6d74_667a);
    const random = prng.random();
    var text: [256]u8 = undefined;
    var iteration: usize = 0;
    while (iteration < 256) : (iteration += 1) {
        const len = random.intRangeAtMost(usize, 0, text.len);
        for (text[0..len]) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        var parsed = parseExpression(allocator, text[0..len], &.{}, &sources, result) catch continue;
        parsed.deinit(allocator);
    }
}
