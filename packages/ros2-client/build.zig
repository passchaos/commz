const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Filter integration tests by name");
    const test_filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};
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

    const msg_gen_mod = b.addModule("msg_gen", .{
        .root_source_file = b.path("src/msg_gen.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(&run_tests.step);

    const msg_gen_tests = b.addTest(.{ .root_module = msg_gen_mod });
    const run_msg_gen_tests = b.addRunArtifact(msg_gen_tests);
    test_step.dependOn(&run_msg_gen_tests.step);

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
    });
    integration_mod.addImport("ros2_client", mod);
    const integration_tests = b.addTest(.{ .root_module = integration_mod, .filters = test_filters });
    const run_integration = b.addRunArtifact(integration_tests);
    test_step.dependOn(&run_integration.step);
    const integration_step = b.step("test-integration", "Run ROS 2 integration tests");
    integration_step.dependOn(&run_integration.step);

    const msg_gen_cli_mod = b.createModule(.{
        .root_source_file = b.path("tools/ros2_msg_gen.zig"),
        .target = target,
        .optimize = optimize,
    });
    msg_gen_cli_mod.addImport("msg_gen", msg_gen_mod);
    const msg_gen_cli = b.addExecutable(.{ .name = "ros2-msg-gen", .root_module = msg_gen_cli_mod });
    const install_msg_gen = b.addInstallArtifact(msg_gen_cli, .{});
    b.getInstallStep().dependOn(&install_msg_gen.step);
    const msg_gen_step = b.step("msg-gen", "Install ros2-msg-gen");
    msg_gen_step.dependOn(&install_msg_gen.step);

    // Generate types from the checked-in fixtures and compile them.
    const gen_run = b.addRunArtifact(msg_gen_cli);
    const fixture_path = "tests/msg_gen/fixtures";
    gen_run.addArgs(&.{ "generate", "--interface-dir" });
    gen_run.addDirectoryArg(b.path(fixture_path));
    const io = b.graph.io;
    var fixture_dir = b.build_root.handle.openDir(io, fixture_path, .{ .iterate = true }) catch
        @panic("cannot open ROS interface test fixtures");
    defer fixture_dir.close(io);
    var fixtures = fixture_dir.walk(b.allocator) catch @panic("cannot walk ROS interface test fixtures");
    defer fixtures.deinit();
    while (fixtures.next(io) catch @panic("cannot read ROS interface test fixtures")) |entry| {
        if (entry.kind == .file) gen_run.addFileInput(b.path(b.pathJoin(&.{ fixture_path, entry.path })));
    }
    gen_run.addArg("--out");
    const generated = gen_run.addOutputFileArg("generated.zig");
    const generated_mod = b.createModule(.{
        .root_source_file = generated,
        .target = target,
        .optimize = optimize,
    });
    generated_mod.addImport("ddsz", ddsz_dep.module("ddsz"));
    const generated_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/msg_gen/generated_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    generated_test_mod.addImport("generated", generated_mod);
    generated_test_mod.addImport("ddsz", ddsz_dep.module("ddsz"));
    const generated_tests = b.addTest(.{ .root_module = generated_test_mod });
    const run_generated_tests = b.addRunArtifact(generated_tests);
    test_step.dependOn(&run_generated_tests.step);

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
