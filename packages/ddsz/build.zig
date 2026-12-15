const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Run tests whose name contains this text");
    const test_filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};

    const vail_dep = b.dependency("vail", .{ .target = target, .optimize = optimize });
    const vail = vail_dep.module("vail");
    addVailArm64Assembly(b, vail_dep, vail, target, optimize);
    const ipc_dep = b.dependency("ipc", .{ .target = target, .optimize = optimize });
    const discovery_dep = b.dependency("discovery", .{ .target = target, .optimize = optimize });
    // Exported as a package module so sibling packages (e.g. ros2-client) can
    // import the library through a path dependency.
    const root_mod = b.addModule("ddsz", .{
        .root_source_file = b.path("src/ddsz.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vail", .module = vail },
            .{ .name = "ipc", .module = ipc_dep.module("ipc") },
            .{ .name = "discovery", .module = discovery_dep.module("discovery") },
        },
    });

    const lib = b.addLibrary(.{
        .name = "ddsz",
        .root_module = root_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    const tests = b.addTest(.{ .root_module = root_mod, .filters = test_filters });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    const vail_link = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/vail_link.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "vail", .module = vail }},
    }) });
    const vail_link_step = b.step("test-vail-link", "Verify the Vail crypto dependency links and signs");
    vail_link_step.dependOn(&b.addRunArtifact(vail_link).step);

    const heartbeat_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{"heartbeat emission"} });
    const run_heartbeat_tests = b.addRunArtifact(heartbeat_tests);
    const heartbeat_step = b.step("test-heartbeats", "Verify heartbeat transmission counts on UDP packets");
    heartbeat_step.dependOn(&run_heartbeat_tests.step);

    const fragment_repair_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{"NACK_FRAG repair"} });
    const run_fragment_repair_tests = b.addRunArtifact(fragment_repair_tests);
    const fragment_repair_step = b.step("test-fragment-repair", "Verify fragment repair targets the discovered reader");
    fragment_repair_step.dependOn(&run_fragment_repair_tests.step);

    const fragment_recovery_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{ "fragment recovery", "NACK_FRAG repair" } });
    const run_fragment_recovery_tests = b.addRunArtifact(fragment_recovery_tests);
    const fragment_recovery_step = b.step("test-fragment-recovery", "Verify bounded fragment retry scheduling and ACK cleanup");
    fragment_recovery_step.dependOn(&run_fragment_recovery_tests.step);

    const sample_recovery_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{ "sample recovery", "ACKNACK repair" } });
    const run_sample_recovery_tests = b.addRunArtifact(sample_recovery_tests);
    const sample_recovery_step = b.step("test-sample-recovery", "Verify whole-sample retry deadlines and repair packet grouping");
    sample_recovery_step.dependOn(&run_sample_recovery_tests.step);

    const recovery_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{ "fragment recovery", "sample recovery", "NACK_FRAG repair", "ACKNACK repair" } });
    const run_recovery_tests = b.addRunArtifact(recovery_tests);
    const recovery_step = b.step("test-recovery", "Verify sample and fragment repair scheduling and packet lifecycles");
    recovery_step.dependOn(&run_recovery_tests.step);

    const fragment_feedback_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{"fragment feedback"} });
    const run_fragment_feedback_tests = b.addRunArtifact(fragment_feedback_tests);
    const fragment_feedback_step = b.step("test-fragment-feedback", "Verify fragment receive feedback counts and sample windows");
    fragment_feedback_step.dependOn(&run_fragment_feedback_tests.step);

    const receive_feedback_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{ "fragment feedback", "sample feedback" } });
    const run_receive_feedback_tests = b.addRunArtifact(receive_feedback_tests);
    const receive_feedback_step = b.step("test-receive-feedback", "Verify bounded sample and fragment receive feedback");
    receive_feedback_step.dependOn(&run_receive_feedback_tests.step);

    const datagram_feedback_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{"datagram feedback"} });
    const run_datagram_feedback_tests = b.addRunArtifact(datagram_feedback_tests);
    const datagram_feedback_step = b.step("test-datagram-feedback", "Verify feedback observes every DATA in a received message");
    datagram_feedback_step.dependOn(&run_datagram_feedback_tests.step);

    // Integration test suite (separate root so unit tests stay fast).
    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
    });
    integration_mod.addImport("ddsz", root_mod);
    const integration_tests = b.addTest(.{ .root_module = integration_mod, .filters = test_filters });
    const run_integration = b.addRunArtifact(integration_tests);
    const integration_step = b.step("test-integration", "Run integration tests");
    integration_step.dependOn(&run_integration.step);

    const application_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{"application polling"} });
    const application_integration_tests = b.addTest(.{ .root_module = integration_mod, .filters = &.{ "app-thread", "application polling" } });
    const application_step = b.step("test-application-polling", "Verify nonblocking takes, bounded reception and callback threads");
    application_step.dependOn(&b.addRunArtifact(application_tests).step);
    application_step.dependOn(&b.addRunArtifact(application_integration_tests).step);

    const reactor_tests = b.addTest(.{ .root_module = root_mod, .filters = &.{ "reactor scheduling", "receive spin interval", "application polling" } });
    const reactor_step = b.step("test-reactor-scheduling", "Verify application ownership, lease resumption and event control service");
    reactor_step.dependOn(&b.addRunArtifact(reactor_tests).step);
    reactor_step.dependOn(&b.addRunArtifact(application_integration_tests).step);

    const loss_tests = b.addTest(.{
        .root_module = integration_mod,
        .filters = &.{"reliable delivery recovers"},
    });
    const run_loss = b.addRunArtifact(loss_tests);
    const loss_step = b.step("test-loss", "Run the packet-loss recovery test");
    loss_step.dependOn(&run_loss.step);

    const all_tests = b.step("test-all", "Run unit and integration tests");
    all_tests.dependOn(&run_tests.step);
    all_tests.dependOn(&run_integration.step);

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    bench_mod.addImport("ddsz", root_mod);
    const bench_exe = b.addExecutable(.{ .name = "ddsz-bench", .root_module = bench_mod });
    b.installArtifact(bench_exe);
    const bench_run = b.addRunArtifact(bench_exe);
    if (b.args) |args| bench_run.addArgs(args);
    const bench_step = b.step("bench", "Run the ddsz benchmark");
    bench_step.dependOn(&bench_run.step);

    const protocol_mod = b.createModule(.{
        .root_source_file = b.path("bench/protocol/ddsz.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    protocol_mod.addImport("ddsz", root_mod);
    const protocol_options = b.addOptions();
    // Report the imported library's actual module setting, which can differ
    // from the ReleaseFast benchmark adapter.
    protocol_options.addOption(std.builtin.OptimizeMode, "library_optimize", optimize);
    protocol_mod.addOptions("bench_build_options", protocol_options);
    const protocol_exe = b.addExecutable(.{ .name = "ddsz-protocol-bench", .root_module = protocol_mod });
    const protocol_install = b.addInstallArtifact(protocol_exe, .{});
    b.getInstallStep().dependOn(&protocol_install.step);
    const protocol_step = b.step("protocol-bench", "Build the checked UDP protocol benchmark");
    protocol_step.dependOn(&protocol_install.step);

    // IDL-to-Zig compiler.
    const idlc_mod = b.createModule(.{
        .root_source_file = b.path("tools/ddsz_idlc.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    idlc_mod.addImport("ddsz", root_mod);
    const idlc_exe = b.addExecutable(.{ .name = "ddsz-idlc", .root_module = idlc_mod });
    b.installArtifact(idlc_exe);

    // Interop CLI used against CycloneDDS / FastDDS peers.
    const tool_mod = b.createModule(.{
        .root_source_file = b.path("tools/ddsz_tool.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    tool_mod.addImport("ddsz", root_mod);
    const tool_exe = b.addExecutable(.{ .name = "ddsz-tool", .root_module = tool_mod });
    b.installArtifact(tool_exe);

    // Participant-profile interop fixture: creates a participant from a
    // FastDDS XML <participant> profile and publishes/subscribes raw samples.
    const profile_peer_mod = b.createModule(.{
        .root_source_file = b.path("tools/interop/profile_peer.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    profile_peer_mod.addImport("ddsz", root_mod);
    const profile_peer_exe = b.addExecutable(.{ .name = "ddsz-profile-peer", .root_module = profile_peer_mod });
    b.installArtifact(profile_peer_exe);
}

fn addVailArm64Assembly(
    b: *std.Build,
    dep: *std.Build.Dependency,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    if (target.result.cpu.arch != .aarch64 or target.result.os.tag != .linux) return;
    if (optimize != .ReleaseFast and optimize != .ReleaseSafe) return;

    // The pinned Vail revision embeds its Linux ARM64 assembly, but these
    // alternate kernels are separate sources. Link them from the dependency.
    for ([_][]const u8{
        "src/crypto/ec/p256_field_mul_alt_arm64.S",
        "src/crypto/ec/p256_field_square_alt_arm64.S",
        "src/crypto/ec/p256_point_double_alt_arm64.S",
        "src/crypto/ec/p256_point_mixed_add_alt_arm64.S",
    }) |path| module.addAssemblyFile(dep.path(path));

    // The Ed25519 sources use Mach-O page-relocation spelling. Use the
    // equivalent ELF relocation for the local constant table on Linux.
    const generated = b.addWriteFiles();
    for ([_]struct { path: []const u8, table: []const u8 }{
        .{
            .path = "src/crypto/kex/ed25519_scalarmulbase_alt_arm64.S",
            .table = "edwards25519_scalarmulbase_alt_constant",
        },
        .{
            .path = "src/crypto/sign/ed25519_scalarmuldouble_alt_arm64.S",
            .table = "edwards25519_scalarmuldouble_alt_constant",
        },
    }) |kernel| {
        const source = dep.builder.build_root.handle.readFileAlloc(
            b.graph.io,
            kernel.path,
            b.allocator,
            .limited(8 * 1024 * 1024),
        ) catch @panic("cannot read Vail Ed25519 ARM64 assembly");
        const low = std.mem.replaceOwned(
            u8,
            b.allocator,
            source,
            b.fmt("{s}@PAGEOFF", .{kernel.table}),
            b.fmt(":lo12:{s}", .{kernel.table}),
        ) catch @panic("OOM");
        const elf = std.mem.replaceOwned(u8, b.allocator, low, "@PAGE", "") catch @panic("OOM");
        module.addAssemblyFile(generated.add(std.fs.path.basename(kernel.path), elf));
    }
}
