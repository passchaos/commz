//! DDS-Security permissions documents.
//!
//! The permissions document is an XML document signed as a clear-signed
//! S/MIME message (PKCS#7 SignedData, detached). Documents received from a
//! peer during authentication are verified against the configured permissions
//! CA before any rule is enforced; local enforcement covers publish/subscribe
//! topic rules and domain ranges.

const std = @import("std");
const data_tags = @import("data_tags.zig");
const signed_document = @import("security_signed_document.zig");

pub const Operation = enum { publish, subscribe };
pub const RuleKind = enum { allow, deny };

pub const Rule = struct {
    kind: RuleKind,
    min_domain: u32 = 0,
    max_domain: u32 = 230,
    publish: bool = false,
    subscribe: bool = false,
    publish_topics: []Topic = &.{},
    subscribe_topics: []Topic = &.{},
    publish_partitions: []Topic = &.{},
    subscribe_partitions: []Topic = &.{},
    publish_data_tags: []data_tags.Tag = &.{},
    subscribe_data_tags: []data_tags.Tag = &.{},
    publish_has_data_tags: bool = false,
    subscribe_has_data_tags: bool = false,
};

pub const Topic = struct {
    expression: []const u8,
};

pub const Permissions = struct {
    subject: []const u8 = "",
    rules: []Rule = &.{},
    /// Result when no allow/deny rule matches.
    default_allow: bool = false,
    /// Validity period as Unix seconds; 0 means "not specified".
    not_before: i64 = 0,
    not_after: i64 = 0,

    pub fn deinit(self: *Permissions, gpa: std.mem.Allocator) void {
        gpa.free(self.subject);
        for (self.rules) |*rule| {
            for ([_][]Topic{
                rule.publish_topics,
                rule.subscribe_topics,
                rule.publish_partitions,
                rule.subscribe_partitions,
            }) |topics| {
                for (topics) |*topic| gpa.free(topic.expression);
                gpa.free(topics);
            }
            for ([_][]data_tags.Tag{
                rule.publish_data_tags,
                rule.subscribe_data_tags,
            }) |tags| {
                for (tags) |tag| {
                    gpa.free(tag.name);
                    gpa.free(tag.value);
                }
                gpa.free(tags);
            }
        }
        gpa.free(self.rules);
        self.* = .{};
    }

    /// DDS-Security validity period check. Missing bounds are unbounded.
    pub fn validAt(self: *const Permissions, now_seconds: i64) bool {
        if (self.not_before != 0 and now_seconds < self.not_before) return false;
        if (self.not_after != 0 and now_seconds > self.not_after) return false;
        return true;
    }

    pub fn allows(self: *const Permissions, domain: u32, topic: []const u8, op: Operation) bool {
        return self.allowsPartition(domain, topic, "", op);
    }

    /// Check an operation with the endpoint's comma-separated partition list.
    pub fn allowsPartition(
        self: *const Permissions,
        domain: u32,
        topic: []const u8,
        partition: []const u8,
        op: Operation,
    ) bool {
        return self.allowsPartitionTags(domain, topic, partition, &.{}, op);
    }

    /// DDS-Security 1.1 data tag rules (9.4.1.3.2.3.1.5 and 9.4.1.3.2.3.2.5).
    /// Allow rules require the endpoint tags to be contained in the listed
    /// tags; a rule without `<data_tags>` defaults to the empty set. Deny
    /// rules apply when the endpoint uses any listed tag; a rule without
    /// `<data_tags>` applies to all endpoints.
    pub fn allowsPartitionTags(
        self: *const Permissions,
        domain: u32,
        topic: []const u8,
        partition: []const u8,
        endpoint_tags: []const data_tags.Tag,
        op: Operation,
    ) bool {
        for (self.rules) |*rule| {
            if (domain < rule.min_domain or domain > rule.max_domain) continue;
            const enabled = switch (op) {
                .publish => rule.publish,
                .subscribe => rule.subscribe,
            };
            if (!enabled) continue;
            const topics = switch (op) {
                .publish => rule.publish_topics,
                .subscribe => rule.subscribe_topics,
            };
            const partitions = switch (op) {
                .publish => rule.publish_partitions,
                .subscribe => rule.subscribe_partitions,
            };
            if (!matchesAny(topics, topic)) continue;
            if (partitions.len != 0 and !partitionsMatch(partitions, partition)) continue;
            const rule_tags = switch (op) {
                .publish => rule.publish_data_tags,
                .subscribe => rule.subscribe_data_tags,
            };
            const has_tags = switch (op) {
                .publish => rule.publish_has_data_tags,
                .subscribe => rule.subscribe_has_data_tags,
            };
            const tag_condition = switch (rule.kind) {
                .allow => if (has_tags)
                    data_tags.isSubset(endpoint_tags, rule_tags)
                else
                    endpoint_tags.len == 0,
                .deny => if (has_tags)
                    data_tags.intersectsAny(endpoint_tags, rule_tags)
                else
                    true,
            };
            if (!tag_condition) continue;
            return rule.kind == .allow;
        }
        return self.default_allow;
    }
};

fn matchesAny(patterns: []const Topic, text: []const u8) bool {
    for (patterns) |candidate| {
        if (globMatch(candidate.expression, text)) return true;
    }
    return false;
}

/// A rule partition matches when any name in the endpoint's comma-separated
/// partition list matches any rule pattern. An empty endpoint list denotes
/// the default (empty) partition.
fn partitionsMatch(patterns: []const Topic, endpoint: []const u8) bool {
    var names = std.mem.splitScalar(u8, endpoint, ',');
    var any = false;
    while (names.next()) |raw| {
        any = true;
        const name = std.mem.trim(u8, raw, " \t");
        if (matchesAny(patterns, name)) return true;
    }
    if (!any) return matchesAny(patterns, "");
    return false;
}

fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var star_text: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_text = t;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            star_text += 1;
            t = star_text;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn trim(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r\n");
}

fn xmlText(xml: []const u8, tag: []const u8) ?[]const u8 {
    var open_buf: [64]u8 = undefined;
    var close_buf: [64]u8 = undefined;
    const open = std.fmt.bufPrint(&open_buf, "<{s}>", .{tag}) catch return null;
    const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch return null;
    const start = std.mem.indexOf(u8, xml, open) orelse return null;
    const rest = xml[start + open.len ..];
    const end = std.mem.indexOf(u8, rest, close) orelse return null;
    return trim(rest[0..end]);
}

fn stripComments(gpa: std.mem.Allocator, xml: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (pos < xml.len) {
        const start = std.mem.indexOfPos(u8, xml, pos, "<!--") orelse {
            try out.appendSlice(gpa, xml[pos..]);
            break;
        };
        try out.appendSlice(gpa, xml[pos..start]);
        const end = std.mem.indexOfPos(u8, xml, start + 4, "-->") orelse break;
        pos = end + 3;
    }
    return out.toOwnedSlice(gpa);
}

/// Extract the signed XML content from a clear-signed S/MIME message. If the
/// input is already plain XML it is returned as-is.
pub fn extractDocument(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, input, "<permissions>") != null and
        std.mem.indexOf(u8, input, "multipart/signed") == null)
    {
        return gpa.dupe(u8, input);
    }
    const boundary_key = "boundary=\"";
    const bpos = std.mem.indexOf(u8, input, boundary_key) orelse
        return gpa.dupe(u8, input);
    const bstart = bpos + boundary_key.len;
    const bend = std.mem.indexOfPos(u8, input, bstart, "\"") orelse
        return gpa.dupe(u8, input);
    const boundary = input[bstart..bend];
    if (boundary.len == 0) return gpa.dupe(u8, input);

    var boundary_buf: [128]u8 = undefined;
    const delimiter = std.fmt.bufPrint(&boundary_buf, "--{s}", .{boundary}) catch
        return gpa.dupe(u8, input);

    const first = std.mem.indexOf(u8, input, delimiter) orelse
        return gpa.dupe(u8, input);
    const part_start = first + delimiter.len;
    const second = std.mem.indexOfPos(u8, input, part_start, delimiter) orelse
        return gpa.dupe(u8, input);
    var part = input[part_start..second];
    // Skip the part headers (up to the first blank line).
    if (std.mem.indexOf(u8, part, "\r\n\r\n")) |idx| {
        part = part[idx + 4 ..];
    } else if (std.mem.indexOf(u8, part, "\n\n")) |idx| {
        part = part[idx + 2 ..];
    }
    return gpa.dupe(u8, trim(part));
}

pub const Error = std.mem.Allocator.Error || error{InvalidPermissions};

pub const VerifyError = signed_document.VerifyError;

/// Verify a PKCS#7 SignedData document (governance or permissions) and
/// return the signed XML content.
pub const verifySignedDocument = signed_document.verifySignedDocument;

fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const adjusted_year = if (month <= 2) year - 1 else year;
    const era = @divFloor(adjusted_year, 400);
    const year_of_era = adjusted_year - era * 400;
    const day_of_year = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

/// Parse the DDS-Security validity timestamp format
/// (`CCYY-MM-DDThh:mm:ss[Z|(+|-)hh:mm]`) into Unix seconds. UTC is assumed
/// when no zone is present, matching CycloneDDS/FastDDS.
fn parseTimestamp(text: []const u8) ?i64 {
    if (text.len < 19) return null;
    if (text[4] != '-' or text[7] != '-' or text[10] != 'T' or
        text[13] != ':' or text[16] != ':') return null;
    const year = std.fmt.parseInt(i64, text[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, text[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, text[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, text[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, text[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, text[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or
        hour > 23 or minute > 59 or second > 60) return null;
    var timestamp = daysFromCivil(year, month, day) * 86400 +
        hour * 3600 + minute * 60 + second;
    // Optional fractional seconds and time-zone suffix.
    var rest = text[19..];
    if (rest.len > 0 and rest[0] == '.') {
        var index: usize = 1;
        while (index < rest.len and std.ascii.isDigit(rest[index])) index += 1;
        rest = rest[index..];
    }
    if (rest.len > 0) {
        if (rest[0] == 'Z') return timestamp;
        if (rest[0] != '+' and rest[0] != '-') return null;
        if (rest.len < 6) return null;
        const offset_hour = std.fmt.parseInt(i64, rest[1..3], 10) catch return null;
        const offset_minute = std.fmt.parseInt(i64, rest[4..6], 10) catch return null;
        if (offset_hour > 23 or offset_minute > 59) return null;
        const offset = offset_hour * 3600 + offset_minute * 60;
        timestamp += if (rest[0] == '+') -offset else offset;
    }
    return timestamp;
}

fn parseList(
    gpa: std.mem.Allocator,
    scope: []const u8,
    item_tag: []const u8,
) Error![]Topic {
    var open_buf: [64]u8 = undefined;
    var close_buf: [64]u8 = undefined;
    const open = std.fmt.bufPrint(&open_buf, "<{s}>", .{item_tag}) catch
        return error.InvalidPermissions;
    const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{item_tag}) catch
        return error.InvalidPermissions;
    var list: std.ArrayList(Topic) = .empty;
    errdefer {
        for (list.items) |*topic| gpa.free(topic.expression);
        list.deinit(gpa);
    }
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, scope, pos, open)) |start| {
        const end = std.mem.indexOfPos(u8, scope, start, close) orelse
            return error.InvalidPermissions;
        const expression = trim(scope[start + open.len .. end]);
        pos = end + close.len;
        try list.append(gpa, .{ .expression = try gpa.dupe(u8, expression) });
    }
    return list.toOwnedSlice(gpa);
}

/// Parse the `<publish>` or `<subscribe>` scope of an allow/deny rule.
fn parseScope(
    gpa: std.mem.Allocator,
    block: []const u8,
    tag: []const u8,
    topics: *[]Topic,
    partitions: *[]Topic,
    rule_tags: *[]data_tags.Tag,
    has_tags: *bool,
) Error!void {
    var open_buf: [64]u8 = undefined;
    var close_buf: [64]u8 = undefined;
    const open = std.fmt.bufPrint(&open_buf, "<{s}>", .{tag}) catch
        return error.InvalidPermissions;
    const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch
        return error.InvalidPermissions;
    const start = std.mem.indexOf(u8, block, open) orelse return;
    const end = std.mem.indexOfPos(u8, block, start, close) orelse
        return error.InvalidPermissions;
    const scope = block[start + open.len .. end];
    topics.* = try parseList(gpa, scope, "topic");
    partitions.* = try parseList(gpa, scope, "partition");
    const tags_open = "<data_tags>";
    const tags_close = "</data_tags>";
    if (std.mem.indexOf(u8, scope, tags_open)) |tags_start| {
        const tags_end = std.mem.indexOfPos(u8, scope, tags_start, tags_close) orelse
            return error.InvalidPermissions;
        const tags_block = scope[tags_start + tags_open.len .. tags_end];
        var list: std.ArrayList(data_tags.Tag) = .empty;
        errdefer {
            for (list.items) |item| {
                gpa.free(item.name);
                gpa.free(item.value);
            }
            list.deinit(gpa);
        }
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, tags_block, pos, "<tag>")) |tag_start| {
            const tag_end = std.mem.indexOfPos(u8, tags_block, tag_start, "</tag>") orelse
                return error.InvalidPermissions;
            const tag_block = tags_block[tag_start + "<tag>".len .. tag_end];
            const name = xmlText(tag_block, "name") orelse return error.InvalidPermissions;
            const value = xmlText(tag_block, "value") orelse return error.InvalidPermissions;
            try list.append(gpa, .{
                .name = try gpa.dupe(u8, name),
                .value = try gpa.dupe(u8, value),
            });
            pos = tag_end + "</tag>".len;
        }
        rule_tags.* = try list.toOwnedSlice(gpa);
        has_tags.* = true;
    }
}

/// Parse a permissions XML document (or a clear-signed S/MIME wrapper around
/// one). Unknown elements are ignored.
pub fn parse(gpa: std.mem.Allocator, input: []const u8) Error!Permissions {
    const document = try extractDocument(gpa, input);
    defer gpa.free(document);
    const clean = try stripComments(gpa, document);
    defer gpa.free(clean);

    var permissions = Permissions{};
    errdefer permissions.deinit(gpa);
    if (xmlText(clean, "subject_name")) |subject|
        permissions.subject = try gpa.dupe(u8, subject);
    if (xmlText(clean, "default")) |value|
        permissions.default_allow = std.mem.eql(u8, value, "ALLOW");
    if (xmlText(clean, "not_before")) |value|
        permissions.not_before = parseTimestamp(value) orelse 0;
    if (xmlText(clean, "not_after")) |value|
        permissions.not_after = parseTimestamp(value) orelse 0;

    var rules: std.ArrayList(Rule) = .empty;
    errdefer {
        for (rules.items) |*rule| {
            for ([_][]Topic{
                rule.publish_topics,
                rule.subscribe_topics,
                rule.publish_partitions,
                rule.subscribe_partitions,
            }) |topics| {
                for (topics) |*topic| gpa.free(topic.expression);
                gpa.free(topics);
            }
            for ([_][]data_tags.Tag{
                rule.publish_data_tags,
                rule.subscribe_data_tags,
            }) |tags| {
                for (tags) |tag| {
                    gpa.free(tag.name);
                    gpa.free(tag.value);
                }
                gpa.free(tags);
            }
        }
        rules.deinit(gpa);
    }
    // DDS Security 1.1 9.4.1.3.2.3.1: rules are checked in document order, so
    // allow and deny rules must be parsed in the order they appear.
    const allow_open = "<allow_rule>";
    const allow_close = "</allow_rule>";
    const deny_open = "<deny_rule>";
    const deny_close = "</deny_rule>";
    var pos: usize = 0;
    while (true) {
        const allow_pos = std.mem.indexOfPos(u8, clean, pos, allow_open);
        const deny_pos = std.mem.indexOfPos(u8, clean, pos, deny_open);
        var kind: RuleKind = undefined;
        var start: usize = undefined;
        if (allow_pos) |a| {
            if (deny_pos) |d| {
                if (d < a) {
                    kind = .deny;
                    start = d;
                } else {
                    kind = .allow;
                    start = a;
                }
            } else {
                kind = .allow;
                start = a;
            }
        } else if (deny_pos) |d| {
            kind = .deny;
            start = d;
        } else break;
        const close = if (kind == .allow) allow_close else deny_close;
        const end = std.mem.indexOfPos(u8, clean, start, close) orelse
            return error.InvalidPermissions;
        const block = clean[start .. end + close.len];
        pos = end + close.len;

        var rule = Rule{ .kind = kind };
        if (xmlText(block, "min")) |value| rule.min_domain = std.fmt.parseInt(u32, value, 10) catch 0;
        if (xmlText(block, "max")) |value| rule.max_domain = std.fmt.parseInt(u32, value, 10) catch 230;
        rule.publish = std.mem.indexOf(u8, block, "<publish>") != null;
        rule.subscribe = std.mem.indexOf(u8, block, "<subscribe>") != null;
        try parseScope(gpa, block, "publish", &rule.publish_topics, &rule.publish_partitions, &rule.publish_data_tags, &rule.publish_has_data_tags);
        try parseScope(gpa, block, "subscribe", &rule.subscribe_topics, &rule.subscribe_partitions, &rule.subscribe_data_tags, &rule.subscribe_has_data_tags);
        try rules.append(gpa, rule);
    }
    permissions.rules = try rules.toOwnedSlice(gpa);
    return permissions;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const sample_permissions =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<dds xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
    \\  <permissions>
    \\    <grant name="test_grant">
    \\      <subject_name>O=ddsz,CN=ddsz Test RSA</subject_name>
    \\      <validity>
    \\        <not_before>2020-01-01T00:00:00</not_before>
    \\        <not_after>2035-01-01T00:00:00</not_after>
    \\      </validity>
    \\      <allow_rule>
    \\        <domains><id_range><min>0</min><max>230</max></id_range></domains>
    \\        <publish><topics><topic>ddsz/*</topic></topics></publish>
    \\        <subscribe><topics><topic>ddsz/*</topic></topics></subscribe>
    \\      </allow_rule>
    \\      <default>DENY</default>
    \\    </grant>
    \\  </permissions>
    \\</dds>
;

test "permissions: parses subject and topic rules" {
    var permissions = try parse(testing.allocator, sample_permissions);
    defer permissions.deinit(testing.allocator);
    try testing.expectEqualStrings("O=ddsz,CN=ddsz Test RSA", permissions.subject);
    try testing.expect(permissions.allows(212, "ddsz/interop", .publish));
    try testing.expect(permissions.allows(212, "ddsz/interop", .subscribe));
    try testing.expect(!permissions.allows(212, "other/topic", .publish));
    try testing.expect(!permissions.allows(231, "ddsz/interop", .publish));
}

test "permissions: enforces the validity period" {
    var permissions = try parse(testing.allocator, sample_permissions);
    defer permissions.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 1577836800), permissions.not_before);
    try testing.expectEqual(@as(i64, 2051222400), permissions.not_after);
    try testing.expect(permissions.validAt(1700000000));
    try testing.expect(!permissions.validAt(1560000000));
    try testing.expect(!permissions.validAt(2051222401));
}

test "permissions: extracts the signed content from clear-signed S/MIME" {
    const smime =
        "MIME-Version: 1.0\r\n" ++
        "Content-Type: multipart/signed; protocol=\"application/x-pkcs7-signature\"; micalg=\"sha-256\"; boundary=\"----X\"\r\n" ++
        "\r\n" ++
        "This is an S/MIME signed message\r\n" ++
        "\r\n" ++
        "------X\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        sample_permissions ++
        "\r\n" ++
        "------X\r\n" ++
        "Content-Type: application/x-pkcs7-signature; name=\"smime.p7s\"\r\n" ++
        "Content-Transfer-Encoding: base64\r\n" ++
        "\r\n" ++
        "AAAA\r\n" ++
        "------X--\r\n";
    var permissions = try parse(testing.allocator, smime);
    defer permissions.deinit(testing.allocator);
    try testing.expectEqualStrings("O=ddsz,CN=ddsz Test RSA", permissions.subject);
    try testing.expect(permissions.allows(212, "ddsz/interop", .publish));
}

test "permissions: publish and subscribe scopes are independent" {
    const scoped =
        \\<dds><permissions><grant name="scoped">
        \\  <subject_name>O=ddsz,CN=ddsz Test RSA</subject_name>
        \\  <allow_rule>
        \\    <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\    <publish>
        \\      <topics><topic>pub/*</topic></topics>
        \\      <partitions><partition>alpha</partition></partitions>
        \\    </publish>
        \\    <subscribe>
        \\      <topics><topic>sub/*</topic></topics>
        \\      <partitions><partition>beta</partition></partitions>
        \\    </subscribe>
        \\  </allow_rule>
        \\  <default>DENY</default>
        \\</grant></permissions></dds>
    ;
    var permissions = try parse(testing.allocator, scoped);
    defer permissions.deinit(testing.allocator);
    try testing.expect(permissions.allowsPartition(0, "pub/x", "alpha", .publish));
    try testing.expect(!permissions.allowsPartition(0, "pub/x", "alpha", .subscribe));
    try testing.expect(permissions.allowsPartition(0, "sub/x", "beta", .subscribe));
    try testing.expect(!permissions.allowsPartition(0, "sub/x", "beta", .publish));
    try testing.expect(!permissions.allowsPartition(0, "pub/x", "beta", .publish));
    try testing.expect(permissions.allowsPartition(0, "pub/x", "alpha,gamma", .publish));
    try testing.expect(!permissions.allowsPartition(0, "other/x", "alpha", .publish));
}

test "permissions: parses data tags in publish and subscribe scopes" {
    const tagged =
        \\<dds><permissions><grant name="tagged">
        \\  <subject_name>O=ddsz,CN=ddsz Test RSA</subject_name>
        \\  <allow_rule>
        \\    <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\    <publish>
        \\      <topics><topic>tagged/*</topic></topics>
        \\      <data_tags>
        \\        <tag><name>classification</name><value>secret</value></tag>
        \\        <tag><name>region</name><value>eu</value></tag>
        \\      </data_tags>
        \\    </publish>
        \\    <subscribe>
        \\      <topics><topic>tagged/*</topic></topics>
        \\      <data_tags>
        \\        <tag><name>classification</name><value>secret</value></tag>
        \\      </data_tags>
        \\    </subscribe>
        \\  </allow_rule>
        \\  <default>DENY</default>
        \\</grant></permissions></dds>
    ;
    var permissions = try parse(testing.allocator, tagged);
    defer permissions.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), permissions.rules.len);
    try testing.expectEqual(@as(usize, 2), permissions.rules[0].publish_data_tags.len);
    try testing.expect(permissions.rules[0].publish_has_data_tags);
    try testing.expectEqualStrings("classification", permissions.rules[0].publish_data_tags[0].name);
    try testing.expectEqualStrings("secret", permissions.rules[0].publish_data_tags[0].value);
    try testing.expectEqual(@as(usize, 1), permissions.rules[0].subscribe_data_tags.len);
    try testing.expect(permissions.rules[0].subscribe_has_data_tags);

    const secret = data_tags.Tag{ .name = "classification", .value = "secret" };
    const eu = data_tags.Tag{ .name = "region", .value = "eu" };
    const public = data_tags.Tag{ .name = "classification", .value = "public" };
    // The endpoint tag set must be contained in the rule tag set.
    try testing.expect(permissions.allowsPartitionTags(0, "tagged/x", "", &.{}, .publish));
    try testing.expect(permissions.allowsPartitionTags(0, "tagged/x", "", &.{secret}, .publish));
    try testing.expect(permissions.allowsPartitionTags(0, "tagged/x", "", &.{ secret, eu }, .publish));
    try testing.expect(!permissions.allowsPartitionTags(0, "tagged/x", "", &.{public}, .publish));
    try testing.expect(!permissions.allowsPartitionTags(0, "tagged/x", "", &.{ secret, public }, .publish));
    try testing.expect(permissions.allowsPartitionTags(0, "tagged/x", "", &.{secret}, .subscribe));
    try testing.expect(!permissions.allowsPartitionTags(0, "tagged/x", "", &.{eu}, .subscribe));
}

test "permissions: data tag deny rules intersect and defaults apply" {
    const tagged =
        \\<dds><permissions><grant name="tagged-deny">
        \\  <subject_name>O=ddsz,CN=ddsz Test RSA</subject_name>
        \\  <deny_rule>
        \\    <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\    <publish>
        \\      <topics><topic>secret/*</topic></topics>
        \\      <data_tags>
        \\        <tag><name>classification</name><value>top-secret</value></tag>
        \\      </data_tags>
        \\    </publish>
        \\  </deny_rule>
        \\  <allow_rule>
        \\    <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\    <publish>
        \\      <topics><topic>*</topic></topics>
        \\      <data_tags>
        \\        <tag><name>classification</name><value>top-secret</value></tag>
        \\        <tag><name>classification</name><value>public</value></tag>
        \\      </data_tags>
        \\    </publish>
        \\  </allow_rule>
        \\  <default>DENY</default>
        \\</grant></permissions></dds>
    ;
    var permissions = try parse(testing.allocator, tagged);
    defer permissions.deinit(testing.allocator);
    const top_secret = data_tags.Tag{ .name = "classification", .value = "top-secret" };
    const public = data_tags.Tag{ .name = "classification", .value = "public" };
    // The deny rule only applies when one of its tags is used.
    try testing.expect(!permissions.allowsPartitionTags(0, "secret/x", "", &.{top_secret}, .publish));
    try testing.expect(permissions.allowsPartitionTags(0, "secret/x", "", &.{public}, .publish));
    try testing.expect(permissions.allowsPartitionTags(0, "secret/x", "", &.{}, .publish));
    try testing.expect(permissions.allowsPartitionTags(0, "open/x", "", &.{public}, .publish));
}

test "permissions: deny rule without data tags applies to all endpoints" {
    const tagged =
        \\<dds><permissions><grant name="deny-all">
        \\  <subject_name>O=ddsz,CN=ddsz Test RSA</subject_name>
        \\  <deny_rule>
        \\    <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\    <subscribe><topics><topic>blocked/*</topic></topics></subscribe>
        \\  </deny_rule>
        \\  <allow_rule>
        \\    <domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\    <subscribe><topics><topic>*</topic></topics></subscribe>
        \\  </allow_rule>
        \\  <default>DENY</default>
        \\</grant></permissions></dds>
    ;
    var permissions = try parse(testing.allocator, tagged);
    defer permissions.deinit(testing.allocator);
    const tag = data_tags.Tag{ .name = "a", .value = "b" };
    try testing.expect(!permissions.allowsPartitionTags(0, "blocked/x", "", &.{tag}, .subscribe));
    try testing.expect(!permissions.allowsPartitionTags(0, "blocked/x", "", &.{}, .subscribe));
    try testing.expect(!permissions.allowsPartitionTags(0, "open/x", "", &.{tag}, .subscribe));
    try testing.expect(permissions.allowsPartitionTags(0, "open/x", "", &.{}, .subscribe));
}

test "fuzz: random permissions documents do not panic" {
    var prng = std.Random.DefaultPrng.init(0x7065726d);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    var iter: usize = 0;
    while (iter < 2000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        var permissions = parse(testing.allocator, buf[0..len]) catch continue;
        permissions.deinit(testing.allocator);
    }
}
