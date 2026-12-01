//! DDS-XTypes member identifiers shared by CDR and TypeObject generation.
const std = @import("std");

pub const mask: u32 = 0x0fffffff;

/// XTypes 1.3 hashid: first four MD5 octets as LE, restricted to 28 bits.
pub fn hash(name: []const u8) u32 {
    @setEvalBranchQuota(100_000);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(name, &digest, .{});
    return std.mem.readInt(u32, digest[0..4], .little) & mask;
}

pub fn usesHash(comptime T: type) bool {
    if (!@hasDecl(T, "xtypes_autoid_hash")) return false;
    return T.xtypes_autoid_hash;
}

pub fn annotation(comptime T: type, comptime name: []const u8) ?[]const u8 {
    if (!@hasDecl(T, "xtypes_hash_ids")) return null;
    inline for (T.xtypes_hash_ids) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.value;
    }
    return null;
}

/// Explicit ids override the policy. Hash ids use the IDL member name.
pub fn get(comptime T: type, comptime index: usize, comptime name: []const u8) u32 {
    if (@hasDecl(T, "xtypes_member_ids")) {
        const ids = T.xtypes_member_ids;
        if (index < ids.len) return ids[index];
    }
    if (comptime usesHash(T)) return comptime hash(name);
    return @intCast(index);
}

test "hash ids match CycloneDDS annotation oracles" {
    try std.testing.expectEqual(@as(u32, 0x00088a4a), hash("c"));
    try std.testing.expectEqual(@as(u32, 0x01e07782), hash("d"));
    try std.testing.expectEqual(@as(u32, 64291979), hash("first"));
    try std.testing.expectEqual(@as(u32, 182907049), hash("second"));
}
