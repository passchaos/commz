//! Copied beside generated ids.zig and CycloneDDS oracles by the interop gate.
const std = @import("std");
const ddsz = @import("ddsz");
const generated = @import("ids.zig");

test "generated IDL member identities match CycloneDDS TypeObjects" {
    inline for (.{
        .{ generated.ids.HashedUnion, "ids_HashedUnion", "ids::HashedUnion" },
        .{ generated.ids.Mixed, "ids_Mixed", "ids::Mixed" },
        .{ generated.ids.Reordered, "ids_Reordered", "ids::Reordered" },
    }) |case| {
        const set = ddsz.dds.xtypes.buildTypeSet(case[0], &.{}, case[2]).?;
        try std.testing.expectEqualSlices(u8, @embedFile("oracles/" ++ case[1] ++ ".minimal.bin"), set.rootMinimal());
        try std.testing.expectEqualSlices(u8, @embedFile("oracles/" ++ case[1] ++ ".complete.bin"), set.rootComplete());
        const info = ddsz.dds.xtypes.typeInformationSet(&set);
        try std.testing.expectEqualSlices(u8, @embedFile("oracles/" ++ case[1] ++ ".info.bin"), info.slice());
    }
}
