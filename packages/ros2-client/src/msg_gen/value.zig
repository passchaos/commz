//! Parsing of ROS 2 constant values and field default values.
const std = @import("std");
const model = @import("model.zig");

pub const ValueError = error{ InvalidValue, OutOfMemory };

fn setReason(allocator: std.mem.Allocator, reason: *?[]const u8, comptime fmt: []const u8, args: anytype) void {
    reason.* = std.fmt.allocPrint(allocator, fmt, args) catch null;
}

pub fn parseConstantValue(
    allocator: std.mem.Allocator,
    ty: model.BuiltinType,
    text: []const u8,
    reason: *?[]const u8,
) ValueError!model.Value {
    return parsePrimitiveValue(allocator, ty, text, null, reason);
}

pub fn parseDefaultValue(
    allocator: std.mem.Allocator,
    ty: model.FieldType,
    text: []const u8,
    reason: *?[]const u8,
) ValueError!model.Value {
    switch (ty.base) {
        .named => |name| {
            setReason(allocator, reason, "default values are not supported for complex type `{s}/{s}`", .{
                name.package,
                name.name,
            });
            return error.InvalidValue;
        },
        .builtin => |builtin| switch (ty.array) {
            .scalar => return parsePrimitiveValue(allocator, builtin, text, ty.string_bound, reason),
            else => return parseArrayValue(allocator, builtin, ty, text, reason),
        },
    }
}

fn parseArrayValue(
    allocator: std.mem.Allocator,
    builtin: model.BuiltinType,
    ty: model.FieldType,
    text: []const u8,
    reason: *?[]const u8,
) ValueError!model.Value {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') {
        setReason(allocator, reason, "array default value must start with '[' and end with ']': `{s}`", .{text});
        return error.InvalidValue;
    }
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer parts.deinit(allocator);
    if (inner.len != 0) {
        try splitTopLevel(allocator, inner, &parts, reason);
    }

    switch (ty.array) {
        .fixed => |size| if (parts.items.len != size) {
            setReason(allocator, reason, "array default value must have exactly {d} elements, got {d}", .{
                size,
                parts.items.len,
            });
            return error.InvalidValue;
        },
        .bounded => |bound| if (parts.items.len > bound) {
            setReason(allocator, reason, "array default value must have at most {d} elements, got {d}", .{
                bound,
                parts.items.len,
            });
            return error.InvalidValue;
        },
        else => {},
    }

    const values = try allocator.alloc(model.Value, parts.items.len);
    for (parts.items, 0..) |part, index| {
        values[index] = parsePrimitiveValue(allocator, builtin, std.mem.trim(u8, part, " \t"), ty.string_bound, reason) catch |err| {
            if (reason.*) |existing| {
                const with_index = std.fmt.allocPrint(allocator, "element {d}: {s}", .{ index, existing }) catch null;
                if (with_index) |value| reason.* = value;
            }
            return err;
        };
    }
    return .{ .array = values };
}

fn parsePrimitiveValue(
    allocator: std.mem.Allocator,
    ty: model.BuiltinType,
    text: []const u8,
    string_bound: ?usize,
    reason: *?[]const u8,
) ValueError!model.Value {
    switch (ty) {
        .bool_ => {
            const value = parseBool(text) orelse {
                setReason(allocator, reason, "`{s}` is not a valid bool (expected true, false, 1 or 0)", .{text});
                return error.InvalidValue;
            };
            return .{ .boolean = value };
        },
        .float32, .float64 => {
            const value = parseFloat(text) orelse {
                setReason(allocator, reason, "`{s}` is not a valid floating point number", .{text});
                return error.InvalidValue;
            };
            return .{ .float = value };
        },
        .string, .wstring => {
            const value = parseString(allocator, text) catch |err| {
                if (err == error.InvalidValue) {
                    setReason(allocator, reason, "`{s}` is not a valid quoted string", .{text});
                }
                return err;
            };
            if (string_bound) |bound| {
                const length = if (ty == .wstring) utf16Length(value) else value.len;
                if (length > bound) {
                    setReason(allocator, reason, "string must not exceed the maximum length of {d}, got {d}", .{
                        bound,
                        length,
                    });
                    return error.InvalidValue;
                }
            }
            return .{ .string = value };
        },
        else => {
            const value = parseInteger(text) orelse {
                setReason(allocator, reason, "`{s}` is not a valid integer", .{text});
                return error.InvalidValue;
            };
            const range = ty.integerRange() orelse unreachable;
            if (value < range.min or value > range.max) {
                setReason(allocator, reason, "value `{s}` is out of range for `{s}` ({d}..={d})", .{
                    text,
                    ty.asString(),
                    range.min,
                    range.max,
                });
                return error.InvalidValue;
            }
            return .{ .int = value };
        },
    }
}

fn parseBool(text: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(text, "true") or std.mem.eql(u8, text, "1")) return true;
    if (std.ascii.eqlIgnoreCase(text, "false") or std.mem.eql(u8, text, "0")) return false;
    return null;
}

fn parseFloat(text: []const u8) ?f64 {
    var buffer: [128]u8 = undefined;
    const cleaned = cleanUnderscores(&buffer, text) orelse return null;
    if (std.ascii.eqlIgnoreCase(cleaned, "inf") or
        std.ascii.eqlIgnoreCase(cleaned, "+inf") or
        std.ascii.eqlIgnoreCase(cleaned, "infinity") or
        std.ascii.eqlIgnoreCase(cleaned, "+infinity"))
    {
        return std.math.inf(f64);
    }
    if (std.ascii.eqlIgnoreCase(cleaned, "-inf") or std.ascii.eqlIgnoreCase(cleaned, "-infinity")) {
        return -std.math.inf(f64);
    }
    if (std.ascii.eqlIgnoreCase(cleaned, "nan") or
        std.ascii.eqlIgnoreCase(cleaned, "+nan") or
        std.ascii.eqlIgnoreCase(cleaned, "-nan"))
    {
        return std.math.nan(f64);
    }
    return std.fmt.parseFloat(f64, cleaned) catch null;
}

fn cleanUnderscores(buffer: []u8, text: []const u8) ?[]const u8 {
    if (text.len > buffer.len) return null;
    var index: usize = 0;
    for (text) |c| {
        if (c == '_') continue;
        buffer[index] = c;
        index += 1;
    }
    return buffer[0..index];
}

fn parseInteger(text: []const u8) ?i128 {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    var sign: i128 = 1;
    var rest = trimmed;
    if (rest[0] == '-') {
        sign = -1;
        rest = rest[1..];
    } else if (rest[0] == '+') {
        rest = rest[1..];
    }
    var buffer: [128]u8 = undefined;
    const cleaned = cleanUnderscores(&buffer, rest) orelse return null;
    var radix: u8 = 10;
    var digits = cleaned;
    if (cleaned.len > 2 and cleaned[0] == '0') {
        switch (cleaned[1]) {
            'x', 'X' => {
                radix = 16;
                digits = cleaned[2..];
            },
            'o', 'O' => {
                radix = 8;
                digits = cleaned[2..];
            },
            'b', 'B' => {
                radix = 2;
                digits = cleaned[2..];
            },
            else => {},
        }
    }
    if (digits.len == 0) return null;
    const magnitude = std.fmt.parseInt(u128, digits, radix) catch return null;
    if (magnitude > @as(u128, @intCast(std.math.maxInt(i128)))) return null;
    return sign * @as(i128, @intCast(magnitude));
}

fn parseString(allocator: std.mem.Allocator, text: []const u8) ValueError![]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len < 2) return error.InvalidValue;
    const quote = trimmed[0];
    if ((quote != '"' and quote != '\'') or trimmed[trimmed.len - 1] != quote) {
        return error.InvalidValue;
    }
    const inner = trimmed[1 .. trimmed.len - 1];
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < inner.len) : (index += 1) {
        const c = inner[index];
        if (c == '\\' and index + 1 < inner.len and inner[index + 1] == quote) {
            try out.append(allocator, quote);
            index += 1;
        } else if (c == quote) {
            return error.InvalidValue;
        } else {
            try out.append(allocator, c);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn utf16Length(value: []const u8) usize {
    // Count Unicode scalar values; each maps to one or two UTF-16 code units.
    var length: usize = 0;
    var view = std.unicode.Utf8View.init(value) catch return value.len;
    var it = view.iterator();
    while (it.nextCodepoint()) |codepoint| {
        length += if (codepoint > 0xFFFF) 2 else 1;
    }
    return length;
}

/// Split a comma-separated array literal at top level, respecting quotes and
/// nested brackets.
fn splitTopLevel(
    allocator: std.mem.Allocator,
    text: []const u8,
    out: *std.ArrayListUnmanaged([]const u8),
    reason: *?[]const u8,
) ValueError!void {
    var depth: usize = 0;
    var quote: ?u8 = null;
    var start: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const c = text[index];
        if (quote) |q| {
            if (c == '\\' and index + 1 < text.len) {
                index += 1;
            } else if (c == q) {
                quote = null;
            }
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '[', '(' => depth += 1,
            ']', ')' => {
                if (depth == 0) {
                    setReason(allocator, reason, "unbalanced bracket in array default", .{});
                    return error.InvalidValue;
                }
                depth -= 1;
            },
            ',' => if (depth == 0) {
                try out.append(allocator, text[start..index]);
                start = index + 1;
            },
            else => {},
        }
    }
    if (quote != null or depth != 0) {
        setReason(allocator, reason, "unterminated string or bracket in array default", .{});
        return error.InvalidValue;
    }
    try out.append(allocator, text[start..]);
}

test "parses primitive values" {
    const allocator = std.testing.allocator;
    var reason: ?[]const u8 = null;
    try std.testing.expectEqual(model.Value{ .int = 255 }, try parseConstantValue(allocator, .uint8, "0xFF", &reason));
    try std.testing.expectEqual(model.Value{ .int = -3 }, try parseConstantValue(allocator, .int8, "-3", &reason));
    try std.testing.expectEqual(model.Value{ .boolean = true }, try parseConstantValue(allocator, .bool_, "true", &reason));
    try std.testing.expectEqual(model.Value{ .float = 1.5 }, try parseConstantValue(allocator, .float64, "1.5", &reason));
}

test "parses array defaults" {
    const allocator = std.testing.allocator;
    var reason: ?[]const u8 = null;
    const ty = model.FieldType{
        .base = .{ .builtin = .int32 },
        .array = .{ .fixed = 3 },
    };
    const value = try parseDefaultValue(allocator, ty, "[1, 2, 3]", &reason);
    defer allocator.free(value.array);
    try std.testing.expectEqual(@as(usize, 3), value.array.len);
    try std.testing.expectEqual(@as(i128, 2), value.array[1].int);
}

test "rejects out-of-range constants" {
    const allocator = std.testing.allocator;
    var reason: ?[]const u8 = null;
    defer if (reason) |value| allocator.free(value);
    try std.testing.expectError(error.InvalidValue, parseConstantValue(allocator, .uint8, "300", &reason));
    try std.testing.expect(reason != null);
}
