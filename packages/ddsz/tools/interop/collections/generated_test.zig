const std = @import("std");
const ddsz = @import("ddsz");
const types = @import("types.zig").collections;
test "generated collection TypeObjects match CycloneDDS" {
    inline for (.{ .{ types.Sequences, "Sequences" }, .{ types.MutableSequences, "MutableSequences" } }) |case| {
        const set = ddsz.dds.xtypes.buildTypeSet(case[0], &.{}, "collections::" ++ case[1]).?;
        try std.testing.expectEqualSlices(u8, @embedFile("oracles/collections_" ++ case[1] ++ ".minimal.bin"), set.rootMinimal());
        try std.testing.expectEqualSlices(u8, @embedFile("oracles/collections_" ++ case[1] ++ ".complete.bin"), set.rootComplete());
        const info = ddsz.dds.xtypes.typeInformationSet(&set);
        try std.testing.expectEqualSlices(u8, @embedFile("oracles/collections_" ++ case[1] ++ ".info.bin"), info.slice());
    }
}
