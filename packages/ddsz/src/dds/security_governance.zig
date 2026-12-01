//! DDS-Security governance document parsing and protection policy.
//!
//! Only the parts that affect wire behaviour are modelled: participant
//! protection kinds (discovery/liveliness/RTPS) and per-topic endpoint
//! protection kinds (metadata/data), plus the discovery/liveliness and
//! read/write access-control switches. The default document matches the
//! DDS-Security default governance used by CycloneDDS when no governance
//! file is configured.

const std = @import("std");
const sedp = @import("../discovery/sedp.zig");
const spdp = @import("../discovery/spdp.zig");

pub const ProtectionKind = enum {
    none,
    sign,
    encrypt,
    sign_with_origin_authentication,
    encrypt_with_origin_authentication,

    pub fn encrypts(self: ProtectionKind) bool {
        return self == .encrypt or self == .encrypt_with_origin_authentication;
    }

    pub fn protected(self: ProtectionKind) bool {
        return self != .none;
    }

    pub fn originAuthenticated(self: ProtectionKind) bool {
        return self == .sign_with_origin_authentication or
            self == .encrypt_with_origin_authentication;
    }
};

pub const TopicRule = struct {
    expression: []const u8 = "*",
    enable_discovery_protection: bool = true,
    enable_liveliness_protection: bool = true,
    enable_read_access_control: bool = false,
    enable_write_access_control: bool = false,
    metadata_protection: ProtectionKind = .encrypt,
    data_protection: ProtectionKind = .encrypt,
};

pub const DomainRule = struct {
    min_domain: u32 = 0,
    max_domain: u32 = 230,
    allow_unauthenticated: bool = false,
    enable_join_access_control: bool = false,
    discovery_protection: ProtectionKind = .encrypt,
    liveliness_protection: ProtectionKind = .encrypt,
    rtps_protection: ProtectionKind = .none,
    topics: []TopicRule = &.{},
};

pub const Governance = struct {
    domains: []DomainRule,

    pub fn deinit(self: *Governance, gpa: std.mem.Allocator) void {
        for (self.domains) |*domain| {
            for (domain.topics) |*topic| gpa.free(topic.expression);
            gpa.free(domain.topics);
        }
        gpa.free(self.domains);
        self.* = .{ .domains = &.{} };
    }

    pub fn domainRule(self: *const Governance, domain_id: u32) ?*const DomainRule {
        for (self.domains) |*domain| {
            if (domain_id >= domain.min_domain and domain_id <= domain.max_domain) return domain;
        }
        return null;
    }

    pub fn topicRule(self: *const Governance, domain_id: u32, topic_name: []const u8) ?*const TopicRule {
        const domain = self.domainRule(domain_id) orelse return null;
        for (domain.topics) |*rule| {
            if (globMatch(rule.expression, topic_name)) return rule;
        }
        return null;
    }

    /// Participant security information advertised in SPDP.
    pub fn participantSecurityInfo(self: *const Governance, domain_id: u32) spdp.ParticipantSecurityInfo {
        const domain = self.domainRule(domain_id) orelse return .{};
        var info = spdp.ParticipantSecurityInfo{
            .security_attributes = spdp.ParticipantSecurityInfo.is_valid,
            .plugin_security_attributes = spdp.ParticipantSecurityInfo.is_valid,
        };
        if (domain.rtps_protection.protected()) {
            info.security_attributes |= spdp.ParticipantSecurityInfo.rtps_protected;
            if (domain.rtps_protection.encrypts())
                info.plugin_security_attributes |= spdp.ParticipantSecurityInfo.plugin_rtps_encrypted;
            if (domain.rtps_protection.originAuthenticated())
                info.plugin_security_attributes |= spdp.ParticipantSecurityInfo.plugin_rtps_authenticated;
        }
        if (domain.discovery_protection.protected()) {
            info.security_attributes |= spdp.ParticipantSecurityInfo.discovery_protected;
            if (domain.discovery_protection.encrypts())
                info.plugin_security_attributes |= spdp.ParticipantSecurityInfo.plugin_discovery_encrypted;
            if (domain.discovery_protection.originAuthenticated())
                info.plugin_security_attributes |= spdp.ParticipantSecurityInfo.plugin_discovery_authenticated;
        }
        if (domain.liveliness_protection.protected()) {
            info.security_attributes |= spdp.ParticipantSecurityInfo.liveliness_protected;
            if (domain.liveliness_protection.encrypts())
                info.plugin_security_attributes |= spdp.ParticipantSecurityInfo.plugin_liveliness_encrypted;
            if (domain.liveliness_protection.originAuthenticated())
                info.plugin_security_attributes |= spdp.ParticipantSecurityInfo.plugin_liveliness_authenticated;
        }
        return info;
    }

    /// Endpoint security information advertised in SEDP for a topic under
    /// this governance, mirroring CycloneDDS's access-control mapping.
    pub fn endpointSecurityInfo(self: *const Governance, domain_id: u32, topic_name: []const u8) sedp.EndpointSecurityInfo {
        const domain = self.domainRule(domain_id) orelse return .{};
        const rule = self.topicRule(domain_id, topic_name) orelse return .{};
        var info = sedp.EndpointSecurityInfo{
            .security_attributes = sedp.EndpointSecurityInfo.is_valid,
            .plugin_security_attributes = sedp.EndpointSecurityInfo.plugin_is_valid,
        };
        if (rule.enable_discovery_protection)
            info.security_attributes |= sedp.EndpointSecurityInfo.discovery_protected;
        if (rule.enable_liveliness_protection)
            info.security_attributes |= sedp.EndpointSecurityInfo.liveliness_protected;
        if (rule.metadata_protection.protected()) {
            info.security_attributes |= sedp.EndpointSecurityInfo.submessage_protected;
            if (rule.metadata_protection.encrypts())
                info.plugin_security_attributes |= sedp.EndpointSecurityInfo.plugin_submessage_encrypted;
            if (rule.metadata_protection.originAuthenticated())
                info.plugin_security_attributes |= sedp.EndpointSecurityInfo.plugin_submessage_origin_authenticated;
        }
        if (rule.data_protection.protected()) {
            info.security_attributes |= sedp.EndpointSecurityInfo.payload_protected;
            if (rule.data_protection.encrypts()) {
                info.plugin_security_attributes |= sedp.EndpointSecurityInfo.plugin_payload_encrypted;
                info.security_attributes |= sedp.EndpointSecurityInfo.key_protected;
            }
        }
        _ = domain;
        return info;
    }
};

fn globMatch(pattern: []const u8, text: []const u8) bool {
    // Supports '*' and '?' wildcards, which covers the governance topic
    // expressions used in practice.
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

fn parseBool(value: []const u8, default: bool) bool {
    if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1")) return true;
    if (std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "0")) return false;
    return default;
}

fn parseProtection(value: []const u8, default: ProtectionKind) ProtectionKind {
    if (std.mem.eql(u8, value, "NONE")) return .none;
    if (std.mem.eql(u8, value, "SIGN")) return .sign;
    if (std.mem.eql(u8, value, "ENCRYPT")) return .encrypt;
    if (std.mem.eql(u8, value, "SIGN_WITH_ORIGIN_AUTHENTICATION"))
        return .sign_with_origin_authentication;
    if (std.mem.eql(u8, value, "ENCRYPT_WITH_ORIGIN_AUTHENTICATION"))
        return .encrypt_with_origin_authentication;
    return default;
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

pub const Error = std.mem.Allocator.Error || error{InvalidGovernance};

/// Parse a governance XML document. Unknown elements are ignored; a document
/// without any domain rule is rejected.
pub fn parse(gpa: std.mem.Allocator, xml: []const u8) Error!Governance {
    const clean = try stripComments(gpa, xml);
    defer gpa.free(clean);

    var domains: std.ArrayList(DomainRule) = .empty;
    errdefer {
        for (domains.items) |*domain| {
            for (domain.topics) |*topic| gpa.free(topic.expression);
            gpa.free(domain.topics);
        }
        domains.deinit(gpa);
    }

    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, clean, pos, "<domain_rule>")) |start| {
        const end = std.mem.indexOfPos(u8, clean, start, "</domain_rule>") orelse
            return error.InvalidGovernance;
        const block = clean[start .. end + "</domain_rule>".len];
        pos = end + "</domain_rule>".len;

        var rule = DomainRule{};
        if (xmlText(block, "min")) |value| rule.min_domain = std.fmt.parseInt(u32, value, 10) catch 0;
        if (xmlText(block, "max")) |value| rule.max_domain = std.fmt.parseInt(u32, value, 10) catch 230;
        if (xmlText(block, "allow_unauthenticated_participants")) |value|
            rule.allow_unauthenticated = parseBool(value, false);
        if (xmlText(block, "enable_join_access_control")) |value|
            rule.enable_join_access_control = parseBool(value, false);
        if (xmlText(block, "discovery_protection_kind")) |value|
            rule.discovery_protection = parseProtection(value, .encrypt);
        if (xmlText(block, "liveliness_protection_kind")) |value|
            rule.liveliness_protection = parseProtection(value, .encrypt);
        if (xmlText(block, "rtps_protection_kind")) |value|
            rule.rtps_protection = parseProtection(value, .none);

        var topics: std.ArrayList(TopicRule) = .empty;
        errdefer {
            for (topics.items) |*topic| gpa.free(topic.expression);
            topics.deinit(gpa);
        }
        var topic_pos: usize = 0;
        while (std.mem.indexOfPos(u8, block, topic_pos, "<topic_rule>")) |ts| {
            const te = std.mem.indexOfPos(u8, block, ts, "</topic_rule>") orelse
                return error.InvalidGovernance;
            const tb = block[ts .. te + "</topic_rule>".len];
            topic_pos = te + "</topic_rule>".len;

            var topic = TopicRule{};
            if (xmlText(tb, "topic_expression")) |value|
                topic.expression = try gpa.dupe(u8, value);
            if (xmlText(tb, "enable_discovery_protection")) |value|
                topic.enable_discovery_protection = parseBool(value, true);
            if (xmlText(tb, "enable_liveliness_protection")) |value|
                topic.enable_liveliness_protection = parseBool(value, true);
            if (xmlText(tb, "enable_read_access_control")) |value|
                topic.enable_read_access_control = parseBool(value, false);
            if (xmlText(tb, "enable_write_access_control")) |value|
                topic.enable_write_access_control = parseBool(value, false);
            if (xmlText(tb, "metadata_protection_kind")) |value|
                topic.metadata_protection = parseProtection(value, .encrypt);
            if (xmlText(tb, "data_protection_kind")) |value|
                topic.data_protection = parseProtection(value, .encrypt);
            try topics.append(gpa, topic);
        }
        rule.topics = try topics.toOwnedSlice(gpa);
        try domains.append(gpa, rule);
    }

    if (domains.items.len == 0) return error.InvalidGovernance;
    return .{ .domains = try domains.toOwnedSlice(gpa) };
}

/// The DDS-Security default governance (all domains 0..230, metadata/data
/// protection ENCRYPT, RTPS protection NONE).
pub fn defaultGovernance(gpa: std.mem.Allocator) Error!Governance {
    const topics = try gpa.alloc(TopicRule, 1);
    errdefer gpa.free(topics);
    topics[0] = .{ .expression = try gpa.dupe(u8, "*") };
    const domains = try gpa.alloc(DomainRule, 1);
    domains[0] = .{ .topics = topics };
    return .{ .domains = domains };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const sample_governance =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<dds xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
    \\  <domain_access_rules>
    \\    <domain_rule>
    \\      <domains><id_range><min>0</min><max>230</max></id_range></domains>
    \\      <allow_unauthenticated_participants>false</allow_unauthenticated_participants>
    \\      <enable_join_access_control>false</enable_join_access_control>
    \\      <discovery_protection_kind>NONE</discovery_protection_kind>
    \\      <liveliness_protection_kind>NONE</liveliness_protection_kind>
    \\      <rtps_protection_kind>NONE</rtps_protection_kind>
    \\      <topic_access_rules>
    \\        <topic_rule>
    \\          <topic_expression>*</topic_expression>
    \\          <enable_discovery_protection>false</enable_discovery_protection>
    \\          <enable_liveliness_protection>false</enable_liveliness_protection>
    \\          <enable_read_access_control>false</enable_read_access_control>
    \\          <enable_write_access_control>false</enable_write_access_control>
    \\          <metadata_protection_kind>NONE</metadata_protection_kind>
    \\          <data_protection_kind>NONE</data_protection_kind>
    \\        </topic_rule>
    \\      </topic_access_rules>
    \\    </domain_rule>
    \\  </domain_access_rules>
    \\</dds>
;

test "governance: parses protection kinds and topic rules" {
    var governance = try parse(testing.allocator, sample_governance);
    defer governance.deinit(testing.allocator);

    const domain = governance.domainRule(212).?;
    try testing.expectEqual(ProtectionKind.none, domain.discovery_protection);
    try testing.expectEqual(ProtectionKind.none, domain.liveliness_protection);
    try testing.expectEqual(ProtectionKind.none, domain.rtps_protection);
    const topic = governance.topicRule(212, "ddsz/interop").?;
    try testing.expectEqual(ProtectionKind.none, topic.metadata_protection);
    try testing.expectEqual(ProtectionKind.none, topic.data_protection);

    const info = governance.endpointSecurityInfo(212, "ddsz/interop");
    try testing.expect((info.security_attributes & sedp.EndpointSecurityInfo.is_valid) != 0);
    try testing.expectEqual(@as(u32, 0), info.security_attributes & sedp.EndpointSecurityInfo.payload_protected);
    try testing.expectEqual(@as(u32, 0), info.security_attributes & sedp.EndpointSecurityInfo.submessage_protected);
}

test "governance: default policy matches CycloneDDS default masks" {
    var governance = try defaultGovernance(testing.allocator);
    defer governance.deinit(testing.allocator);
    const info = governance.endpointSecurityInfo(212, "ddsz/interop");
    try testing.expectEqual(@as(u32, 0x8000007c), info.security_attributes);
    try testing.expectEqual(@as(u32, 0x80000003), info.plugin_security_attributes);
}

test "governance: topic wildcard matching" {
    try testing.expect(globMatch("*", "anything"));
    try testing.expect(globMatch("ddsz/*", "ddsz/interop"));
    try testing.expect(!globMatch("ddsz/*", "other/interop"));
    try testing.expect(globMatch("a?c", "abc"));
}
