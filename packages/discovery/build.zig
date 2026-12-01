const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ipc_dep = b.dependency("ipc", .{ .target = target, .optimize = optimize });

    const mod = b.addModule("discovery", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ipc", .module = ipc_dep.module("ipc") }},
    });

    const lib = b.addLibrary(.{
        .name = "discovery",
        .root_module = mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "ipc", .module = ipc_dep.module("ipc") }},
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run local discovery unit tests");
    test_step.dependOn(&run_tests.step);
}
