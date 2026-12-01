const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ipc_dep = b.dependency("ipc", .{ .target = target, .optimize = optimize });

    const mod = b.addModule("device", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ipc", .module = ipc_dep.module("ipc") }},
    });

    const lib = b.addLibrary(.{
        .name = "device",
        .root_module = mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    const helper_mod = b.createModule(.{
        .root_source_file = b.path("examples/cuda_ipc_child.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    helper_mod.addImport("device", mod);
    const helper = b.addExecutable(.{ .name = "commz-cuda-ipc-child", .root_module = helper_mod });
    const install_helper = b.addInstallArtifact(helper, .{});
    b.getInstallStep().dependOn(&install_helper.step);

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
    run_tests.step.dependOn(&install_helper.step);
    run_tests.setEnvironmentVariable("COMMZ_CUDA_IPC_HELPER", b.pathJoin(&.{ b.install_prefix, "bin", "commz-cuda-ipc-child" }));
    const test_step = b.step("test", "Run device unit tests");
    test_step.dependOn(&run_tests.step);
}
