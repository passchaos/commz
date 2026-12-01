//! Parser for ROS 2 `.msg`, `.srv` and `.action` definitions.
//!
//! The grammar follows `rosidl_adapter.parser`: comments start at the first
//! `#`, fields are `type name [default]`, constants are `type NAME=value`,
//! arrays use `T[]`, `T[N]`, `T[<=N]`, strings may be bounded with
//! `string<=N`, and `.srv`/`.action` sections are separated by `---` lines.
const std = @import("std");
const model = @import("model.zig");
const names = @import("names.zig");
const value_mod = @import("value.zig");

pub const Diagnostic = struct {
    file: []const u8,
    line: usize,
    column: usize,
    message: []const u8,
};

pub const Diagnostics = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged(Diagnostic) = .empty,

    pub fn init(allocator: std.mem.Allocator) Diagnostics {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Diagnostics) void {
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn add(self: *Diagnostics, file: []const u8, line: usize, column: usize, message: []const u8) !void {
        try self.items.append(self.allocator, .{
            .file = file,
            .line = line,
            .column = column,
            .message = message,
        });
    }
};

pub const ParseError = error{ ParseFailed, OutOfMemory };

const Context = struct {
    allocator: std.mem.Allocator,
    source_name: []const u8,
    diagnostics: *Diagnostics,

    fn fail(self: *Context, line: usize, comptime fmt: []const u8, args: anytype) ParseError {
        const message = std.fmt.allocPrint(self.allocator, fmt, args) catch return error.OutOfMemory;
        self.diagnostics.add(self.source_name, line, 0, message) catch return error.OutOfMemory;
        return error.ParseFailed;
    }
};

const FieldDraft = struct {
    name: []const u8,
    ty: model.FieldType,
    default: ?model.Value,
    docs: std.ArrayListUnmanaged([]const u8) = .empty,
    synthetic: bool = false,
};

const ConstantDraft = struct {
    name: []const u8,
    ty: model.BuiltinType,
    value: model.Value,
    docs: std.ArrayListUnmanaged([]const u8) = .empty,
};

const LastElement = union(enum) {
    none,
    field: usize,
    constant: usize,
};

/// Parse a `.msg` message source.
pub fn parseMessage(
    allocator: std.mem.Allocator,
    package: []const u8,
    name: []const u8,
    source: []const u8,
    source_name: []const u8,
    diagnostics: *Diagnostics,
) ParseError!model.MessageSpec {
    return parseMessageImpl(allocator, package, name, .msg, source, source_name, diagnostics, false);
}

pub fn parseService(
    allocator: std.mem.Allocator,
    package: []const u8,
    name: []const u8,
    source: []const u8,
    source_name: []const u8,
    diagnostics: *Diagnostics,
) ParseError!model.ServiceSpec {
    var ctx = Context{ .allocator = allocator, .source_name = source_name, .diagnostics = diagnostics };
    const sections = try splitSections(&ctx, source, 1);
    const request_name = try std.fmt.allocPrint(allocator, "{s}_Request", .{name});
    const response_name = try std.fmt.allocPrint(allocator, "{s}_Response", .{name});
    const request = try parseMessageImpl(allocator, package, request_name, .srv, sections[0], source_name, diagnostics, true);
    const response = try parseMessageImpl(allocator, package, response_name, .srv, sections[1], source_name, diagnostics, true);
    return .{
        .package = package,
        .name = name,
        .docs = request.docs,
        .request = request,
        .response = response,
        .source = source_name,
    };
}

pub fn parseAction(
    allocator: std.mem.Allocator,
    package: []const u8,
    name: []const u8,
    source: []const u8,
    source_name: []const u8,
    diagnostics: *Diagnostics,
) ParseError!model.ActionSpec {
    var ctx = Context{ .allocator = allocator, .source_name = source_name, .diagnostics = diagnostics };
    const sections = try splitSections(&ctx, source, 2);
    const goal_name = try std.fmt.allocPrint(allocator, "{s}_Goal", .{name});
    const result_name = try std.fmt.allocPrint(allocator, "{s}_Result", .{name});
    const feedback_name = try std.fmt.allocPrint(allocator, "{s}_Feedback", .{name});
    const goal = try parseMessageImpl(allocator, package, goal_name, .action, sections[0], source_name, diagnostics, true);
    const result = try parseMessageImpl(allocator, package, result_name, .action, sections[1], source_name, diagnostics, true);
    const feedback = try parseMessageImpl(allocator, package, feedback_name, .action, sections[2], source_name, diagnostics, true);
    return expandAction(allocator, package, name, source_name, goal, result, feedback);
}

fn parseMessageImpl(
    allocator: std.mem.Allocator,
    package: []const u8,
    name: []const u8,
    namespace: model.Namespace,
    source: []const u8,
    source_name: []const u8,
    diagnostics: *Diagnostics,
    synthetic: bool,
) ParseError!model.MessageSpec {
    var ctx = Context{ .allocator = allocator, .source_name = source_name, .diagnostics = diagnostics };

    const normalized = try allocator.alloc(u8, source.len);
    for (source, 0..) |byte, index| {
        normalized[index] = if (byte == '\t') ' ' else byte;
    }

    var message_docs: std.ArrayListUnmanaged([]const u8) = .empty;
    var orphan_docs: std.ArrayListUnmanaged([]const u8) = .empty;
    var pending_docs: std.ArrayListUnmanaged([]const u8) = .empty;
    var fields: std.ArrayListUnmanaged(FieldDraft) = .empty;
    var constants: std.ArrayListUnmanaged(ConstantDraft) = .empty;
    var last: LastElement = .none;
    var field_names: std.StringHashMapUnmanaged(void) = .empty;
    var constant_names: std.StringHashMapUnmanaged(void) = .empty;

    var line_number: usize = 1;
    var lines = std.mem.splitScalar(u8, normalized, '\n');
    var in_header = true;
    while (lines.next()) |raw_line| : (line_number += 1) {
        var line = std.mem.trimEnd(u8, raw_line, " \t\r");
        if (in_header and line.len > 0 and line[0] == '#') {
            try message_docs.append(allocator, line[1..]);
            continue;
        }
        in_header = false;
        if (line.len == 0) continue;

        if (std.mem.indexOfScalar(u8, line, '#')) |comment_start| {
            const code = line[0..comment_start];
            const comment = line[comment_start + 1 ..];
            if (std.mem.trim(u8, code, " \t").len == 0) {
                switch (last) {
                    .field => |index| try fields.items[index].docs.append(allocator, comment),
                    .constant => |index| try constants.items[index].docs.append(allocator, comment),
                    .none => try orphan_docs.append(allocator, comment),
                }
                continue;
            }
            try pending_docs.append(allocator, comment);
            line = std.mem.trimEnd(u8, code, " \t");
            if (line.len == 0) continue;
        }

        const space = std.mem.indexOfScalar(u8, line, ' ') orelse {
            return ctx.fail(line_number, "expected `type name` or `type NAME=value`", .{});
        };
        const type_string = line[0..space];
        var rest = std.mem.trimStart(u8, line[space + 1 ..], " \t");
        if (rest.len == 0) {
            return ctx.fail(line_number, "missing field name after type `{s}`", .{type_string});
        }

        const equals_index = std.mem.indexOfScalar(u8, rest, '=');
        const is_constant = if (equals_index) |equals|
            names.isValidConstantName(std.mem.trim(u8, rest[0..equals], " \t"))
        else
            false;
        if (is_constant) {
            const equals = equals_index.?;
            const constant_name = std.mem.trimEnd(u8, rest[0..equals], " \t");
            const value_text = std.mem.trimStart(u8, rest[equals + 1 ..], " \t");
            const builtin = model.BuiltinType.fromPrimitive(type_string) orelse {
                return ctx.fail(line_number, "constant type `{s}` must be a primitive type", .{type_string});
            };
            if (!names.isValidConstantName(constant_name)) {
                return ctx.fail(line_number, "`{s}` is not a valid constant name", .{constant_name});
            }
            if (constant_names.contains(constant_name)) {
                return ctx.fail(line_number, "duplicate constant name `{s}`", .{constant_name});
            }
            var reason: ?[]const u8 = null;
            const value = value_mod.parseConstantValue(allocator, builtin, value_text, &reason) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidValue => return ctx.fail(line_number, "invalid constant value: {s}", .{reason orelse "invalid value"}),
            };
            try constant_names.put(allocator, constant_name, {});
            var draft = ConstantDraft{
                .name = try allocator.dupe(u8, constant_name),
                .ty = builtin,
                .value = value,
            };
            for (pending_docs.items) |doc| try draft.docs.append(allocator, doc);
            pending_docs.clearRetainingCapacity();
            try constants.append(allocator, draft);
            last = .{ .constant = constants.items.len - 1 };
            continue;
        }

        var field_name = rest;
        var default_text: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, rest, ' ')) |default_space| {
            field_name = rest[0..default_space];
            const text = std.mem.trimStart(u8, rest[default_space + 1 ..], " \t");
            if (text.len != 0) default_text = text;
        }
        if (!names.isValidFieldName(field_name)) {
            return ctx.fail(line_number, "`{s}` is not a valid field name", .{field_name});
        }
        if (field_names.contains(field_name)) {
            return ctx.fail(line_number, "duplicate field name `{s}`", .{field_name});
        }
        const field_type = parseFieldType(&ctx, type_string, package, line_number) catch |err| return err;
        var default: ?model.Value = null;
        if (default_text) |text| {
            var reason: ?[]const u8 = null;
            default = value_mod.parseDefaultValue(allocator, field_type, text, &reason) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidValue => return ctx.fail(line_number, "invalid field default: {s}", .{reason orelse "invalid value"}),
            };
        }
        try field_names.put(allocator, field_name, {});
        var draft = FieldDraft{
            .name = try allocator.dupe(u8, field_name),
            .ty = field_type,
            .default = default,
        };
        for (pending_docs.items) |doc| try draft.docs.append(allocator, doc);
        pending_docs.clearRetainingCapacity();
        try fields.append(allocator, draft);
        last = .{ .field = fields.items.len - 1 };
    }

    if (fields.items.len == 0) {
        try fields.append(allocator, .{
            .name = "structure_needs_at_least_one_member",
            .ty = .{ .base = .{ .builtin = .uint8 } },
            .default = null,
            .synthetic = true,
        });
    }

    for (orphan_docs.items) |doc| try message_docs.append(allocator, doc);
    for (pending_docs.items) |doc| try message_docs.append(allocator, doc);
    const docs = try normalizeDocs(allocator, message_docs.items);

    const out_fields = try allocator.alloc(model.Field, fields.items.len);
    for (fields.items, 0..) |*draft, index| {
        const docs_result = try normalizeDocsDetailed(allocator, draft.docs.items);
        out_fields[index] = .{
            .name = draft.name,
            .ty = draft.ty,
            .default = draft.default,
            .docs = docs_result.lines,
            .unit = docs_result.unit,
            .synthetic = draft.synthetic,
        };
    }
    const out_constants = try allocator.alloc(model.Constant, constants.items.len);
    for (constants.items, 0..) |*draft, index| {
        const docs_result = try normalizeDocsDetailed(allocator, draft.docs.items);
        out_constants[index] = .{
            .name = draft.name,
            .ty = draft.ty,
            .value = draft.value,
            .docs = docs_result.lines,
            .unit = docs_result.unit,
        };
    }

    return .{
        .package = package,
        .name = name,
        .namespace = namespace,
        .docs = docs,
        .fields = out_fields,
        .constants = out_constants,
        .synthetic = synthetic,
        .source = source_name,
    };
}

fn parseFieldType(
    ctx: *Context,
    text: []const u8,
    context_package: []const u8,
    line: usize,
) ParseError!model.FieldType {
    var base_string = text;
    var array: model.ArrayKind = .scalar;
    if (std.mem.lastIndexOfScalar(u8, text, '[')) |open| {
        if (!std.mem.endsWith(u8, text, "]")) {
            return ctx.fail(line, "array type `{s}` must end with `]`", .{text});
        }
        const inner = text[open + 1 .. text.len - 1];
        if (inner.len == 0) {
            array = .unbounded;
        } else if (std.mem.startsWith(u8, inner, "<=")) {
            array = .{ .bounded = try parsePositiveSize(ctx, inner[2..], text, line) };
        } else {
            array = .{ .fixed = try parsePositiveSize(ctx, inner, text, line) };
        }
        base_string = text[0..open];
    }

    if (std.mem.startsWith(u8, base_string, "string<=")) {
        const bound = try parsePositiveSize(ctx, base_string["string<=".len..], text, line);
        return .{
            .base = .{ .builtin = .string },
            .array = array,
            .string_bound = bound,
        };
    }
    if (std.mem.startsWith(u8, base_string, "wstring<=")) {
        const bound = try parsePositiveSize(ctx, base_string["wstring<=".len..], text, line);
        return .{
            .base = .{ .builtin = .wstring },
            .array = array,
            .string_bound = bound,
        };
    }
    if (model.BuiltinType.fromPrimitive(base_string)) |builtin| {
        return .{ .base = .{ .builtin = builtin }, .array = array };
    }
    if (std.mem.eql(u8, base_string, "time")) {
        return .{
            .base = .{ .named = .{ .package = "builtin_interfaces", .namespace = .msg, .name = "Time" } },
            .array = array,
        };
    }
    if (std.mem.eql(u8, base_string, "duration")) {
        return .{
            .base = .{ .named = .{ .package = "builtin_interfaces", .namespace = .msg, .name = "Duration" } },
            .array = array,
        };
    }

    var parts = std.mem.splitScalar(u8, base_string, '/');
    const first = parts.next() orelse return ctx.fail(line, "empty type name", .{});
    const second = parts.next();
    if (parts.next() != null) {
        return ctx.fail(line, "`{s}` is not a valid type name (expected `Type` or `package/Type`)", .{base_string});
    }
    var package = context_package;
    var type_name = first;
    if (second) |value| {
        package = first;
        type_name = value;
    } else if (std.mem.eql(u8, first, "Header")) {
        package = "std_msgs";
        type_name = "Header";
    }
    if (!names.isValidPackageName(package)) {
        return ctx.fail(line, "`{s}` is not a valid package name", .{package});
    }
    if (!names.isValidMessageName(type_name)) {
        return ctx.fail(line, "`{s}` is not a valid message name", .{type_name});
    }
    return .{
        .base = .{ .named = .{
            .package = package,
            .namespace = .msg,
            .name = type_name,
        } },
        .array = array,
    };
}

fn parsePositiveSize(ctx: *Context, text: []const u8, original: []const u8, line: usize) ParseError!usize {
    const value = std.fmt.parseInt(usize, text, 10) catch {
        return ctx.fail(line, "array/string bound in `{s}` must be a positive integer", .{original});
    };
    if (value == 0) {
        return ctx.fail(line, "array/string bound in `{s}` must be greater than zero", .{original});
    }
    return value;
}

fn splitSections(ctx: *Context, source: []const u8, expected: usize) ParseError![]const []const u8 {
    var separator_lines: std.ArrayListUnmanaged(usize) = .empty;
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var all_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    while (lines.next()) |raw| : (line_number += 1) {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        try all_lines.append(ctx.allocator, line);
        if (std.mem.eql(u8, line, "---")) {
            try separator_lines.append(ctx.allocator, line_number);
        }
    }
    if (separator_lines.items.len != expected) {
        return ctx.fail(0, "expected {d} `---` separator(s), found {d}", .{
            expected,
            separator_lines.items.len,
        });
    }

    const sections = try ctx.allocator.alloc([]const u8, expected + 1);
    var start: usize = 0;
    for (separator_lines.items, 0..) |separator, index| {
        var joined: std.ArrayListUnmanaged(u8) = .empty;
        for (all_lines.items[start..separator], 0..) |line, line_index| {
            if (line_index != 0) try joined.append(ctx.allocator, '\n');
            try joined.appendSlice(ctx.allocator, line);
        }
        sections[index] = try joined.toOwnedSlice(ctx.allocator);
        start = separator + 1;
    }
    var joined: std.ArrayListUnmanaged(u8) = .empty;
    for (all_lines.items[start..], 0..) |line, index| {
        if (index != 0) try joined.append(ctx.allocator, '\n');
        try joined.appendSlice(ctx.allocator, line);
    }
    sections[expected] = try joined.toOwnedSlice(ctx.allocator);
    return sections;
}

const NormalizedDocs = struct {
    lines: []const []const u8,
    unit: ?[]const u8,
};

fn normalizeDocs(allocator: std.mem.Allocator, docs: []const []const u8) ParseError![]const []const u8 {
    const result = try normalizeDocsDetailed(allocator, docs);
    return result.lines;
}

fn normalizeDocsDetailed(allocator: std.mem.Allocator, docs: []const []const u8) ParseError!NormalizedDocs {
    if (docs.len == 0) return .{ .lines = &.{}, .unit = null };

    var joined: std.ArrayListUnmanaged(u8) = .empty;
    for (docs, 0..) |doc, index| {
        if (index != 0) try joined.append(allocator, '\n');
        try joined.appendSlice(allocator, doc);
    }
    var text = joined.items;
    var unit: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, text, '[')) |start| {
        if (std.mem.indexOfScalar(u8, text[start + 1 ..], ']')) |relative_end| {
            const end = start + 1 + relative_end;
            const inner = text[start + 1 .. end];
            if (inner.len != 0 and
                std.mem.indexOfAny(u8, inner, ",\n") == null)
            {
                unit = try allocator.dupe(u8, std.mem.trim(u8, inner, " \t"));
                var remove_start = start;
                while (remove_start > 0 and
                    (text[remove_start - 1] == ' ' or text[remove_start - 1] == '\t'))
                {
                    remove_start -= 1;
                }
                var without: std.ArrayListUnmanaged(u8) = .empty;
                try without.appendSlice(allocator, text[0..remove_start]);
                try without.appendSlice(allocator, text[end + 1 ..]);
                text = without.items;
            }
        }
    }

    var raw_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    var iterator = std.mem.splitScalar(u8, text, '\n');
    while (iterator.next()) |line| {
        try raw_lines.append(allocator, std.mem.trimEnd(u8, line, " \t\r"));
    }

    var begin: usize = 0;
    var end: usize = raw_lines.items.len;
    while (begin < end and raw_lines.items[begin].len == 0) begin += 1;
    while (end > begin and raw_lines.items[end - 1].len == 0) end -= 1;

    var min_indent: usize = std.math.maxInt(usize);
    for (raw_lines.items[begin..end]) |line| {
        if (line.len == 0) continue;
        const indent = line.len - std.mem.trimStart(u8, line, " \t").len;
        min_indent = @min(min_indent, indent);
    }
    if (min_indent == std.math.maxInt(usize)) min_indent = 0;

    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var previous_empty = false;
    for (raw_lines.items[begin..end]) |line| {
        const stripped = if (line.len >= min_indent) line[min_indent..] else line;
        const trimmed = std.mem.trimEnd(u8, stripped, " \t");
        if (trimmed.len == 0) {
            if (previous_empty) continue;
            previous_empty = true;
            try out.append(allocator, "");
        } else {
            previous_empty = false;
            try out.append(allocator, try allocator.dupe(u8, trimmed));
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1].len == 0) _ = out.pop();

    return .{
        .lines = try out.toOwnedSlice(allocator),
        .unit = unit,
    };
}

fn expandAction(
    allocator: std.mem.Allocator,
    package: []const u8,
    name: []const u8,
    source_name: []const u8,
    goal: model.MessageSpec,
    result: model.MessageSpec,
    feedback: model.MessageSpec,
) ParseError!model.ActionSpec {
    const uuid = model.TypeName{ .package = "unique_identifier_msgs", .namespace = .msg, .name = "UUID" };
    const time = model.TypeName{ .package = "builtin_interfaces", .namespace = .msg, .name = "Time" };
    const goal_type = model.TypeName{ .package = package, .namespace = .action, .name = goal.name };
    const result_type = model.TypeName{ .package = package, .namespace = .action, .name = result.name };
    const feedback_type = model.TypeName{ .package = package, .namespace = .action, .name = feedback.name };

    const send_goal_request = try synthesizedMessage(allocator, package, name, "_SendGoal_Request", source_name, &.{
        .{ .name = "goal_id", .ty = namedField(uuid) },
        .{ .name = "goal", .ty = namedField(goal_type) },
    });
    const send_goal_response = try synthesizedMessage(allocator, package, name, "_SendGoal_Response", source_name, &.{
        .{ .name = "accepted", .ty = .{ .base = .{ .builtin = .bool_ } } },
        .{ .name = "stamp", .ty = namedField(time) },
    });
    const get_result_request = try synthesizedMessage(allocator, package, name, "_GetResult_Request", source_name, &.{
        .{ .name = "goal_id", .ty = namedField(uuid) },
    });
    const get_result_response = try synthesizedMessage(allocator, package, name, "_GetResult_Response", source_name, &.{
        .{ .name = "status", .ty = .{ .base = .{ .builtin = .int8 } } },
        .{ .name = "result", .ty = namedField(result_type) },
    });
    const feedback_message = try synthesizedMessage(allocator, package, name, "_FeedbackMessage", source_name, &.{
        .{ .name = "goal_id", .ty = namedField(uuid) },
        .{ .name = "feedback", .ty = namedField(feedback_type) },
    });

    const expanded = try allocator.alloc(model.MessageSpec, 8);
    expanded[0] = goal;
    expanded[1] = result;
    expanded[2] = feedback;
    expanded[3] = send_goal_request;
    expanded[4] = send_goal_response;
    expanded[5] = get_result_request;
    expanded[6] = get_result_response;
    expanded[7] = feedback_message;

    return .{
        .package = package,
        .name = name,
        .docs = goal.docs,
        .goal = goal,
        .result = result,
        .feedback = feedback,
        .expanded = expanded,
        .source = source_name,
    };
}

fn namedField(name: model.TypeName) model.FieldType {
    return .{ .base = .{ .named = name } };
}

fn synthesizedMessage(
    allocator: std.mem.Allocator,
    package: []const u8,
    action_name: []const u8,
    suffix: []const u8,
    source_name: []const u8,
    fields: []const model.Field,
) ParseError!model.MessageSpec {
    const name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ action_name, suffix });
    const copies = try allocator.alloc(model.Field, fields.len);
    @memcpy(copies, fields);
    return .{
        .package = package,
        .name = name,
        .namespace = .action,
        .fields = copies,
        .synthetic = true,
        .source = source_name,
    };
}

test "parses fields, defaults, constants and docs" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics = Diagnostics.init(a);
    defer diagnostics.deinit();

    const source =
        \\# File docs.
        \\
        \\# A value.
        \\float64 value 1.5  # trailing
        \\uint32 length  # length in [m]
        \\uint8 MAX=0xFF
        \\
    ;
    const message = try parseMessage(a, "demo", "Demo", source, "demo/msg/Demo.msg", &diagnostics);
    try std.testing.expectEqualStrings("File docs.", message.docs[0]);
    try std.testing.expectEqual(@as(f64, 1.5), message.field("value").?.default.?.float);
    try std.testing.expectEqualStrings("m", message.field("length").?.unit.?);
    try std.testing.expectEqual(@as(i128, 255), message.constant("MAX").?.value.int);
}

test "parses arrays, bounds and named types" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics = Diagnostics.init(a);
    defer diagnostics.deinit();

    const source =
        \\int32[3] fixed
        \\int32[] dynamic
        \\int32[<=4] bounded
        \\string<=16 bounded_string
        \\geometry_msgs/Point[] points
        \\Local local
        \\Header header
        \\
    ;
    const message = try parseMessage(a, "demo", "Arrays", source, "demo/msg/Arrays.msg", &diagnostics);
    try std.testing.expectEqual(@as(usize, 3), message.field("fixed").?.ty.array.fixed);
    try std.testing.expect(message.field("dynamic").?.ty.array == .unbounded);
    try std.testing.expectEqual(@as(usize, 4), message.field("bounded").?.ty.array.bounded);
    try std.testing.expectEqual(@as(usize, 16), message.field("bounded_string").?.ty.string_bound.?);
    try std.testing.expectEqualStrings("geometry_msgs", message.field("points").?.ty.named().?.package);
    try std.testing.expectEqualStrings("demo", message.field("local").?.ty.named().?.package);
    try std.testing.expectEqualStrings("std_msgs", message.field("header").?.ty.named().?.package);
}

test "parses services and actions" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics = Diagnostics.init(a);
    defer diagnostics.deinit();

    const service = try parseService(a, "demo", "Add", "int32 a\nint32 b\n---\nint32 sum\n", "demo/srv/Add.srv", &diagnostics);
    try std.testing.expectEqualStrings("Add_Request", service.request.name);
    try std.testing.expectEqualStrings("Add_Response", service.response.name);

    const action = try parseAction(a, "demo", "Count", "int32 target\n---\nint32 final\n---\nint32 current\n", "demo/action/Count.action", &diagnostics);
    try std.testing.expectEqual(@as(usize, 8), action.expanded.len);
    try std.testing.expectEqualStrings("Count_SendGoal_Request", action.expanded[3].name);
    try std.testing.expectEqualStrings("goal_id", action.expanded[3].fields[0].name);
    try std.testing.expectEqualStrings("accepted", action.expanded[4].fields[0].name);
}

test "field defaults may contain equals signs" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics = Diagnostics.init(a);
    defer diagnostics.deinit();

    const message = try parseMessage(
        a,
        "demo",
        "Defaults",
        "string text 'a=b'\n",
        "demo/msg/Defaults.msg",
        &diagnostics,
    );
    try std.testing.expectEqualStrings("a=b", message.field("text").?.default.?.string);
}

test "empty messages get the rosidl synthetic field" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics = Diagnostics.init(a);
    defer diagnostics.deinit();

    const message = try parseMessage(a, "demo", "Empty", "\n# only a comment\n", "demo/msg/Empty.msg", &diagnostics);
    try std.testing.expectEqual(@as(usize, 1), message.fields.len);
    try std.testing.expectEqualStrings("structure_needs_at_least_one_member", message.fields[0].name);
}
