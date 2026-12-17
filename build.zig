const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    comptime {
        // Track the 0.16 release line rather than pinning a single patch
        // release; the project targets Zig 0.16.x.
        if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 16) {
            @compileError("commz requires Zig 0.16.x; found " ++ builtin.zig_version_string);
        }
    }

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};

    // Mainline dependencies. Generic cross-machine transport, gRPC, the legacy ROS bridge, Zenoh, MCAP
    // and the extended RPC codecs are deferred; their source stays in the tree
    // but is not part of the default module graph.
    const cpz_dep = b.dependency("cpz", .{
        .target = target,
        .optimize = optimize,
    });
    const ipc_dep = b.dependency("ipc", .{ .target = target, .optimize = optimize });
    const discovery_dep = b.dependency("discovery", .{ .target = target, .optimize = optimize });
    const device_dep = b.dependency("device", .{ .target = target, .optimize = optimize });
    const ddsz_dep = b.dependency("ddsz", .{ .target = target, .optimize = optimize });
    const ros2_dep = b.dependency("ros2_client", .{ .target = target, .optimize = optimize });

    const commz = b.addModule("commz", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "cpz", .module = cpz_dep.module("cpz") },
            .{ .name = "ipc", .module = ipc_dep.module("ipc") },
            .{ .name = "discovery", .module = discovery_dep.module("discovery") },
            .{ .name = "device", .module = device_dep.module("device") },
            .{ .name = "ddsz", .module = ddsz_dep.module("ddsz") },
            .{ .name = "ros2_client", .module = ros2_dep.module("ros2_client") },
        },
    });

    const lib = b.addLibrary(.{
        .name = "commz",
        .root_module = commz,
        .linkage = .static,
    });
    b.installArtifact(lib);

    const unit_tests = b.addTest(.{
        .name = "commz-unit-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "cpz", .module = cpz_dep.module("cpz") },
                .{ .name = "ipc", .module = ipc_dep.module("ipc") },
                .{ .name = "discovery", .module = discovery_dep.module("discovery") },
                .{ .name = "device", .module = device_dep.module("device") },
                .{ .name = "ddsz", .module = ddsz_dep.module("ddsz") },
                .{ .name = "ros2_client", .module = ros2_dep.module("ros2_client") },
            },
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const integration_tests = b.addTest(.{
        .name = "commz-integration-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/integration.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
            },
        }),
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);

    const cpzc = cpz_dep.artifact("cpzc");
    const run_cpzc = b.addRunArtifact(cpzc);
    run_cpzc.addFileArg(b.path("schemas/ping.capnp"));
    const ping_schema = b.createModule(.{
        .root_source_file = run_cpzc.captureStdOut(.{ .basename = "ping.capnp.zig" }),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "cpz", .module = cpz_dep.module("cpz") },
        },
    });
    const rpc_capnp_tests = b.addTest(.{
        .name = "commz-rpc-capnp-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/rpc_capnp.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
                .{ .name = "cpz", .module = cpz_dep.module("cpz") },
                .{ .name = "ping_schema", .module = ping_schema },
            },
        }),
    });
    const run_rpc_capnp_tests = b.addRunArtifact(rpc_capnp_tests);

    const test_step = b.step("test", "Run commz unit and integration tests");
    test_step.dependOn(&run_rpc_capnp_tests.step);
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_integration_tests.step);

    const fuzz_tests = b.addTest(.{
        .name = "commz-fuzz-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
            },
        }),
    });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    const fuzz_step = b.step("fuzz", "Run the bounded wire/ABI fuzz targets");
    fuzz_step.dependOn(&run_fuzz_tests.step);

    // The benchmark is always built optimized so `zig build bench` produces
    // meaningful latency numbers without extra flags. When the CLI already
    // selected ReleaseFast the existing library modules are reused; otherwise
    // dedicated ReleaseFast dependencies are built too, because reusing Debug
    // package modules would silently inflate every number.
    const bench_commz = if (optimize == .ReleaseFast)
        commz
    else blk: {
        const bench_cpz_dep = b.dependency("cpz", .{
            .target = target,
            .optimize = .ReleaseFast,
        });
        const bench_ipc_dep = b.dependency("ipc", .{
            .target = target,
            .optimize = .ReleaseFast,
        });
        const bench_discovery_dep = b.dependency("discovery", .{
            .target = target,
            .optimize = .ReleaseFast,
        });
        const bench_device_dep = b.dependency("device", .{
            .target = target,
            .optimize = .ReleaseFast,
        });
        const bench_ddsz_dep = b.dependency("ddsz", .{
            .target = target,
            .optimize = .ReleaseFast,
        });
        const bench_ros2_dep = b.dependency("ros2_client", .{
            .target = target,
            .optimize = .ReleaseFast,
        });
        break :blk b.addModule("commz-bench", .{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
            .imports = &.{
                .{ .name = "cpz", .module = bench_cpz_dep.module("cpz") },
                .{ .name = "ipc", .module = bench_ipc_dep.module("ipc") },
                .{ .name = "discovery", .module = bench_discovery_dep.module("discovery") },
                .{ .name = "device", .module = bench_device_dep.module("device") },
                .{ .name = "ddsz", .module = bench_ddsz_dep.module("ddsz") },
                .{ .name = "ros2_client", .module = bench_ros2_dep.module("ros2_client") },
            },
        });
    };
    const bench = b.addExecutable(.{
        .name = "commz-ipc-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/ipc_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "commz", .module = bench_commz },
            },
        }),
    });
    const install_bench = b.addInstallArtifact(bench, .{});
    b.getInstallStep().dependOn(&install_bench.step);
    const build_bench = b.step("bench-build", "Build and install the local IPC benchmark");
    build_bench.dependOn(&install_bench.step);
    const run_bench = b.addRunArtifact(bench);
    if (b.args) |args| run_bench.addArgs(args);
    const bench_step = b.step("bench", "Run the local IPC latency/throughput benchmark");
    bench_step.dependOn(&run_bench.step);

    const uds_bench = b.addExecutable(.{
        .name = "commz-uds-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/uds_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "commz", .module = bench_commz },
            },
        }),
    });
    const install_uds_bench = b.addInstallArtifact(uds_bench, .{});
    b.getInstallStep().dependOn(&install_uds_bench.step);
    const uds_bench_build = b.step("uds-bench-build", "Build and install the UDS control-plane benchmark");
    uds_bench_build.dependOn(&install_uds_bench.step);
    const run_uds_bench = b.addRunArtifact(uds_bench);
    if (b.args) |args| run_uds_bench.addArgs(args);
    const uds_bench_step = b.step("uds-bench", "Run the UDS control-plane benchmark");
    uds_bench_step.dependOn(&run_uds_bench.step);

    const demo = b.addExecutable(.{
        .name = "commz-ipc-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/ipc_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "commz", .module = commz },
            },
        }),
    });
    b.installArtifact(demo);
    const run_demo = b.addRunArtifact(demo);
    const demo_step = b.step("demo", "Run the local IPC demo");
    demo_step.dependOn(&run_demo.step);

    const cli = b.addExecutable(.{
        .name = "commz-cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/commz-cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "commz", .module = commz },
            },
        }),
    });
    b.installArtifact(cli);

    const broker_tool = b.addExecutable(.{
        .name = "commz-broker",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/commz-broker.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "commz", .module = commz },
            },
        }),
    });
    b.installArtifact(broker_tool);

    const fmt_paths: []const []const u8 = &.{
        "build.zig",               "src",               "test",                           "bench",                    "examples",                  "tools",
        "packages/ipc/build.zig",  "packages/ipc/src",  "packages/discovery/build.zig",   "packages/discovery/src",   "packages/device/build.zig", "packages/device/src",
        "packages/ddsz/build.zig", "packages/ddsz/src", "packages/ros2-client/build.zig", "packages/ros2-client/src",
    };
    const fmt_step = b.step("fmt", "Format the source tree");
    const fmt = b.addFmt(.{ .paths = fmt_paths });
    fmt_step.dependOn(&fmt.step);

    const fmt_check_step = b.step("fmt-check", "Check formatting without modifying files");
    const fmt_check = b.addFmt(.{ .paths = fmt_paths, .check = true });
    fmt_check_step.dependOn(&fmt_check.step);
}
