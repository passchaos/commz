//! ROS 2 name validation and Zig identifier/literal helpers.
const std = @import("std");

pub fn isLowercaseIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isLower(name[0])) return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return std.mem.indexOf(u8, name, "__") == null and name[name.len - 1] != '_';
}

pub fn isValidPackageName(name: []const u8) bool {
    return isLowercaseIdentifier(name);
}

pub fn isValidFieldName(name: []const u8) bool {
    return isLowercaseIdentifier(name);
}

pub fn isValidMessageName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isUpper(name[0])) return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

pub fn isValidConstantName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isUpper(name[0])) return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return std.mem.indexOf(u8, name, "__") == null and name[name.len - 1] != '_';
}

/// Zig keywords that cannot be used as bare identifiers.
pub fn isKeyword(name: []const u8) bool {
    const keywords = [_][]const u8{
        "addrspace", "align",  "allowzero",   "and",         "anyframe",       "anytype",
        "asm",       "async",  "await",       "break",       "callconv",       "catch",
        "comptime",  "const",  "continue",    "defer",       "else",           "enum",
        "errdefer",  "error",  "export",      "extern",      "fn",             "for",
        "if",        "inline", "linksection", "noalias",     "noinline",       "nosuspend",
        "opaque",    "or",     "orelse",      "packed",      "pub",            "resume",
        "return",    "struct", "suspend",     "switch",      "test",           "threadlocal",
        "try",       "type",   "union",       "unreachable", "usingnamespace", "var",
        "volatile",  "while",
    };
    for (keywords) |keyword| {
        if (std.mem.eql(u8, name, keyword)) return true;
    }
    return false;
}

/// Escape a ROS name for use as a Zig identifier.
pub fn ident(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    if (!isKeyword(name)) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}_", .{name});
}

/// Escape a ROS name into `buffer`, returning the used slice. The buffer must
/// be large enough for `name.len + 1`.
pub fn identInto(buffer: []u8, name: []const u8) ![]const u8 {
    if (!isKeyword(name)) {
        if (buffer.len < name.len) return error.NoSpaceLeft;
        @memcpy(buffer[0..name.len], name);
        return buffer[0..name.len];
    }
    if (buffer.len < name.len + 1) return error.NoSpaceLeft;
    @memcpy(buffer[0..name.len], name);
    buffer[name.len] = '_';
    return buffer[0 .. name.len + 1];
}

/// Zig string literal for arbitrary bytes. Non-UTF-8 input is emitted with
/// `\xNN` escapes.
pub fn stringLiteral(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (value) |byte| {
        if (byte == '\\') {
            try out.appendSlice(allocator, "\\\\");
        } else if (byte == '"') {
            try out.appendSlice(allocator, "\\\"");
        } else if (byte == '\n') {
            try out.appendSlice(allocator, "\\n");
        } else if (byte == '\r') {
            try out.appendSlice(allocator, "\\r");
        } else if (byte == '\t') {
            try out.appendSlice(allocator, "\\t");
        } else if (byte < 0x20 or byte == 0x7f) {
            var buffer: [8]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "\\x{x:0>2}", .{byte}) catch unreachable;
            try out.appendSlice(allocator, text);
        } else {
            try out.append(allocator, byte);
        }
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

/// ROS 2 DDS message type name: `pkg::msg::dds_::Name_`.
pub fn messageTypeName(allocator: std.mem.Allocator, package: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}::msg::dds_::{s}_", .{ package, name });
}

/// ROS 2 DDS service type name: `pkg::srv::dds_::Name_Request_` etc.
pub fn serviceTypeName(
    allocator: std.mem.Allocator,
    package: []const u8,
    name: []const u8,
    suffix: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}::srv::dds_::{s}_{s}", .{ package, name, suffix });
}

/// ROS 2 DDS action type name: `pkg::action::dds_::Name_Goal_` etc.
pub fn actionTypeName(
    allocator: std.mem.Allocator,
    package: []const u8,
    name: []const u8,
    suffix: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}::action::dds_::{s}_{s}", .{ package, name, suffix });
}

test "validates ROS names" {
    try std.testing.expect(isValidPackageName("demo_msgs"));
    try std.testing.expect(!isValidPackageName("Demo"));
    try std.testing.expect(!isValidPackageName("demo__msgs"));
    try std.testing.expect(isValidMessageName("Image4m"));
    try std.testing.expect(!isValidMessageName("image4m"));
    try std.testing.expect(isValidConstantName("MAX_SIZE"));
    try std.testing.expect(!isValidConstantName("max_size"));
}

test "escapes Zig identifiers and literals" {
    const allocator = std.testing.allocator;
    const type_name = try ident(allocator, "type");
    defer allocator.free(type_name);
    try std.testing.expectEqualStrings("type_", type_name);

    const literal = try stringLiteral(allocator, "a\"b\n");
    defer allocator.free(literal);
    try std.testing.expectEqualStrings("\"a\\\"b\\n\"", literal);
}
