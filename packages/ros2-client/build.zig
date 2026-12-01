const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ddsz_dep = b.dependency("ddsz", .{ .target = target, .optimize = optimize });

    const mod = b.addModule("ros2_client", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ddsz", .module = ddsz_dep.module("ddsz") }},
    });

    const lib = b.addLibrary(.{
        .name = "ros2-client",
        .root_module = mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(&run_tests.step);

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
    });
    integration_mod.addImport("ros2_client", mod);
    const integration_tests = b.addTest(.{ .root_module = integration_mod });
    const run_integration = b.addRunArtifact(integration_tests);
    test_step.dependOn(&run_integration.step);

    const examples = [_][]const u8{ "talker", "listener", "add_two_ints_server", "add_two_ints_client", "parameter_node", "fibonacci_action_server", "fibonacci_action_client", "sim_time_listener" };
    for (examples) |name| {
        const example_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
        });
        example_mod.addImport("ros2_client", mod);
        const exe = b.addExecutable(.{ .name = name, .root_module = example_mod });
        b.installArtifact(exe);
    }
}
