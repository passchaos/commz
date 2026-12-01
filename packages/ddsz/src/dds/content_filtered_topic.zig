//! DDS ContentFilteredTopic entities.
//!
//! A ContentFilteredTopic is a TopicDescription that combines a related Topic
//! with a SQL-like filter expression and its parameters. Readers created on
//! the description advertise `PID_CONTENT_FILTER_PROPERTY` under the
//! description's own name, so writers can evaluate the filter and tag samples
//! with `PID_CONTENT_FILTER_INFO`. The related Topic cannot be deleted while
//! the description or any reader created on it still exists.

const std = @import("std");
const content_filter = @import("content_filter.zig");
const filter_mod = @import("filter.zig");
const participant_mod = @import("participant.zig");
const reader_mod = @import("reader.zig");
const topic_mod = @import("topic.zig");

pub const ContentFilteredTopic = struct {
    participant: *participant_mod.Participant,
    name: []u8,
    /// DDS instance handle.
    handle: [16]u8 = [_]u8{0} ** 16,
    related_topic: *topic_mod.Topic,
    expression: []u8,
    parameters: [][]u8 = &.{},
    /// Number of readers created on this description.
    users: usize = 0,
    /// Readers currently attached to this description, used to refresh the
    /// advertised filter when the expression parameters change.
    readers: std.ArrayListUnmanaged(*reader_mod.LocalReader) = .empty,

    /// Allocate and validate a ContentFilteredTopic. The related Topic gains
    /// one user reference, released by `deinit`.
    pub fn init(
        participant: *participant_mod.Participant,
        name: []const u8,
        related_topic: *topic_mod.Topic,
        expression: []const u8,
        parameters: []const []const u8,
    ) !*ContentFilteredTopic {
        if (name.len == 0 or expression.len == 0) return error.InvalidConfig;
        if (parameters.len > content_filter.MAX_PARAMETERS) return error.TooManyParameters;
        try filter_mod.validateSyntax(participant.gpa, expression, parameters);

        const gpa = participant.gpa;
        const self = try gpa.create(ContentFilteredTopic);
        errdefer gpa.destroy(self);
        const name_copy = try gpa.dupe(u8, name);
        errdefer gpa.free(name_copy);
        const expression_copy = try gpa.dupe(u8, expression);
        errdefer gpa.free(expression_copy);
        const parameter_copies = try dupeParameters(gpa, parameters);
        errdefer freeParameters(gpa, parameter_copies);
        self.* = .{
            .participant = participant,
            .name = name_copy,
            .related_topic = related_topic,
            .expression = expression_copy,
            .parameters = parameter_copies,
        };
        return self;
    }

    pub fn deinit(self: *ContentFilteredTopic, gpa: std.mem.Allocator) void {
        self.readers.deinit(gpa);
        freeParameters(gpa, self.parameters);
        gpa.free(self.expression);
        gpa.free(self.name);
        gpa.destroy(self);
    }

    pub fn getName(self: *const ContentFilteredTopic) []const u8 {
        return self.name;
    }

    pub fn getTypeName(self: *const ContentFilteredTopic) []const u8 {
        return self.related_topic.type_name;
    }

    pub fn getParticipant(self: *const ContentFilteredTopic) *participant_mod.Participant {
        return self.participant;
    }

    pub fn getRelatedTopic(self: *const ContentFilteredTopic) *topic_mod.Topic {
        return self.related_topic;
    }

    pub fn getFilterExpression(self: *const ContentFilteredTopic) []const u8 {
        return self.expression;
    }

    pub fn getExpressionParameters(self: *const ContentFilteredTopic) []const []const u8 {
        return self.parameters;
    }

    /// DDS `set_expression_parameters`. Replaces the parameters, rebuilds the
    /// advertised filter property on every attached reader and re-announces
    /// them so peers see the new signature.
    pub fn setExpressionParameters(
        self: *ContentFilteredTopic,
        parameters: []const []const u8,
    ) !void {
        if (parameters.len > content_filter.MAX_PARAMETERS) return error.TooManyParameters;
        const gpa = self.participant.gpa;
        try filter_mod.validateSyntax(gpa, self.expression, parameters);

        const new_parameters = try dupeParameters(gpa, parameters);
        errdefer freeParameters(gpa, new_parameters);

        const participant = self.participant;
        participant.mutex.lock();

        // Build every replacement property before mutating anything so an
        // allocation failure leaves the description and readers unchanged.
        // The reader snapshot keeps the list stable after the mutex is
        // released (another thread may attach or detach a reader).
        const reader_count = self.readers.items.len;
        var readers: []*reader_mod.LocalReader = &.{};
        var new_filters: []content_filter.Owned = &.{};
        if (reader_count != 0) {
            readers = gpa.alloc(*reader_mod.LocalReader, reader_count) catch {
                participant.mutex.unlock();
                return error.OutOfMemory;
            };
            new_filters = gpa.alloc(content_filter.Owned, reader_count) catch {
                gpa.free(readers);
                participant.mutex.unlock();
                return error.OutOfMemory;
            };
            for (self.readers.items, 0..) |reader, index| readers[index] = reader;
        }
        var built: usize = 0;
        while (built < reader_count) : (built += 1) {
            new_filters[built] = content_filter.Owned.init(gpa, .{
                .content_filtered_topic_name = self.name,
                .related_topic_name = self.related_topic.name,
                .filter_class_name = "DDSSQL",
                .filter_expression = self.expression,
                .expression_parameters = new_parameters,
            }) catch |err| {
                for (new_filters[0..built]) |*owned| owned.deinit(gpa);
                if (new_filters.len != 0) gpa.free(new_filters);
                if (readers.len != 0) gpa.free(readers);
                participant.mutex.unlock();
                return err;
            };
        }

        const old_parameters = self.parameters;
        self.parameters = new_parameters;
        for (readers, 0..) |reader, index| {
            var old = reader.content_filter_owned;
            reader.content_filter_owned = new_filters[index];
            reader.content_filter_signature = content_filter.signature(reader.content_filter_owned.view());
            old.deinit(gpa);
        }
        if (new_filters.len != 0) gpa.free(new_filters);
        participant.mutex.unlock();
        defer if (readers.len != 0) gpa.free(readers);

        freeParameters(gpa, old_parameters);

        for (readers) |reader| {
            if (reader.cft_refresh_fn) |refresh| refresh(reader.cft_refresh_context);
            participant.reannounceReader(reader);
        }
    }
};

fn dupeParameters(gpa: std.mem.Allocator, parameters: []const []const u8) ![][]u8 {
    const copies = try gpa.alloc([]u8, parameters.len);
    var filled: usize = 0;
    errdefer {
        for (copies[0..filled]) |parameter| gpa.free(parameter);
        gpa.free(copies);
    }
    while (filled < parameters.len) : (filled += 1) {
        copies[filled] = try gpa.dupe(u8, parameters[filled]);
    }
    return copies;
}

fn freeParameters(gpa: std.mem.Allocator, parameters: [][]u8) void {
    for (parameters) |parameter| gpa.free(parameter);
    if (parameters.len != 0) gpa.free(parameters);
}

const testing = std.testing;

test "content filtered topic parameter syntax validation" {
    const allocator = testing.allocator;
    try filter_mod.validateSyntax(allocator, "value > %0", &.{"5"});
    try testing.expectError(
        error.InvalidExpression,
        filter_mod.validateSyntax(allocator, "value > %1", &.{"5"}),
    );
    try testing.expectError(
        error.InvalidExpression,
        filter_mod.validateSyntax(allocator, "value >", &.{}),
    );
    try testing.expectError(
        error.InvalidExpression,
        filter_mod.validateSyntax(allocator, "value > %0", &.{"'unterminated"}),
    );
}

test "content filtered topic parameter duplication" {
    const allocator = testing.allocator;
    const parameters = try dupeParameters(allocator, &.{ "one", "two" });
    defer freeParameters(allocator, parameters);
    try testing.expectEqual(@as(usize, 2), parameters.len);
    try testing.expectEqualStrings("one", parameters[0]);
    try testing.expectEqualStrings("two", parameters[1]);
}
