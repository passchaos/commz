const std = @import("std");
const builtin = @import("builtin");

const required_zig_version = "0.16.0";

pub fn build(b: *std.Build) void {
    comptime {
        if (!std.mem.eql(u8, builtin.zig_version_string, required_zig_version)) {
            @compileError("commz requires Zig " ++ required_zig_version ++ "; found " ++ builtin.zig_version_string);
        }
    }

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};

    const zio_dep = b.dependency("zio", .{
        .target = target,
        .optimize = optimize,
    });
    const cpz_dep = b.dependency("cpz", .{
        .target = target,
        .optimize = optimize,
    });
    const fbz_dep = b.dependency("fbz", .{
        .target = target,
        .optimize = optimize,
    });
    const mcap_dep = b.dependency("mcap", .{
        .target = target,
        .optimize = optimize,
    });
    const netz_dep = b.dependency("netz", .{
        .target = target,
        .optimize = optimize,
    });
    const vort_dep = b.dependency("vort", .{
        .target = target,
        .optimize = optimize,
    });
    const vail_dep = b.dependency("vail", .{
        .target = target,
        .optimize = optimize,
    });
    const pbz_dep = b.dependency("pbz", .{
        .target = target,
        .optimize = optimize,
    });
    const boltha_dep = b.dependency("boltha", .{
        .target = target,
        .optimize = optimize,
    });

    const commz = b.addModule("commz", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zio", .module = zio_dep.module("zio") },
            .{ .name = "cpz", .module = cpz_dep.module("cpz") },
            .{ .name = "fbz", .module = fbz_dep.module("fbz") },
            .{ .name = "mcap", .module = mcap_dep.module("mcap") },
            .{ .name = "netz", .module = netz_dep.module("netz") },
            .{ .name = "vort", .module = vort_dep.module("vort") },
            .{ .name = "vail", .module = vail_dep.module("vail") },
            .{ .name = "pbz", .module = pbz_dep.module("pbz") },
            .{ .name = "boltha", .module = boltha_dep.module("boltha") },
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
                .{ .name = "fbz", .module = fbz_dep.module("fbz") },
                .{ .name = "mcap", .module = mcap_dep.module("mcap") },
                .{ .name = "netz", .module = netz_dep.module("netz") },
                .{ .name = "vort", .module = vort_dep.module("vort") },
                .{ .name = "vail", .module = vail_dep.module("vail") },
                .{ .name = "pbz", .module = pbz_dep.module("pbz") },
                .{ .name = "boltha", .module = boltha_dep.module("boltha") },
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

    const cuda_helper = b.addExecutable(.{
        .name = "commz-cuda-ipc-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/cuda_ipc_child.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "commz", .module = commz },
            },
        }),
    });
    b.installArtifact(cuda_helper);
    run_unit_tests.step.dependOn(b.getInstallStep());
    run_unit_tests.setEnvironmentVariable("COMMZ_CUDA_IPC_HELPER", b.pathJoin(&.{ b.install_prefix, "bin", "commz-cuda-ipc-child" }));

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

    const pbz_plugin = pbz_dep.artifact("protoc-gen-pbz");
    const run_protoc = b.addSystemCommand(&.{"protoc"});
    run_protoc.addPrefixedArtifactArg("--plugin=protoc-gen-pbz=", pbz_plugin);
    run_protoc.addArg("--proto_path=.");
    const pbz_out = run_protoc.addPrefixedOutputDirectoryArg("--pbz_out=", "pbz-generated");
    run_protoc.addFileInput(b.path("schemas/ping.proto"));
    run_protoc.addArg("schemas/ping.proto");
    const pbz_schema = b.createModule(.{
        .root_source_file = pbz_out.path(b, "schemas/ping.pb.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pbz", .module = pbz_dep.module("pbz") },
        },
    });
    const rpc_pbz_tests = b.addTest(.{
        .name = "commz-rpc-pbz-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/rpc_pbz.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
                .{ .name = "pbz", .module = pbz_dep.module("pbz") },
                .{ .name = "ping_proto", .module = pbz_schema },
            },
        }),
    });
    const run_rpc_pbz_tests = b.addRunArtifact(rpc_pbz_tests);

    const rpc_grpc_tests = b.addTest(.{
        .name = "commz-rpc-grpc-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/rpc_grpc.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
                .{ .name = "netz", .module = netz_dep.module("netz") },
                .{ .name = "pbz", .module = pbz_dep.module("pbz") },
                .{ .name = "ping_proto", .module = pbz_schema },
            },
        }),
    });
    const run_rpc_grpc_tests = b.addRunArtifact(rpc_grpc_tests);

    const rpc_parquet_tests = b.addTest(.{
        .name = "commz-rpc-parquet-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/rpc_parquet.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
                .{ .name = "boltha", .module = boltha_dep.module("boltha") },
            },
        }),
    });
    const run_rpc_parquet_tests = b.addRunArtifact(rpc_parquet_tests);

    const rpc_arrow_tests = b.addTest(.{
        .name = "commz-rpc-arrow-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/rpc_arrow.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
                .{ .name = "boltha", .module = boltha_dep.module("boltha") },
            },
        }),
    });
    const run_rpc_arrow_tests = b.addRunArtifact(rpc_arrow_tests);

    const fbzc = fbz_dep.artifact("fbzc");
    const run_fbzc = b.addRunArtifact(fbzc);
    run_fbzc.addFileArg(b.path("schemas/ping.fbs"));
    const ping_fbs = b.createModule(.{
        .root_source_file = run_fbzc.captureStdOut(.{ .basename = "ping.fbs.zig" }),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "fbz", .module = fbz_dep.module("fbz") },
        },
    });
    const rpc_flatbuffers_tests = b.addTest(.{
        .name = "commz-rpc-flatbuffers-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/rpc_flatbuffers.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
                .{ .name = "fbz", .module = fbz_dep.module("fbz") },
                .{ .name = "ping_fbs", .module = ping_fbs },
            },
        }),
    });
    const run_rpc_flatbuffers_tests = b.addRunArtifact(rpc_flatbuffers_tests);

    const test_step = b.step("test", "Run commz unit and integration tests");
    test_step.dependOn(&run_rpc_capnp_tests.step);
    test_step.dependOn(&run_rpc_pbz_tests.step);
    test_step.dependOn(&run_rpc_grpc_tests.step);
    test_step.dependOn(&run_rpc_parquet_tests.step);
    test_step.dependOn(&run_rpc_arrow_tests.step);
    test_step.dependOn(&run_rpc_flatbuffers_tests.step);
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_integration_tests.step);

    const enable_ros = b.option(bool, "ros", "Build the optional r2z ROS2 bridge") orelse false;
    if (enable_ros) {
        const r2z_dep = b.dependency("r2z", .{
            .target = target,
            .optimize = optimize,
        });
        const ros_module = b.addModule("commz_ros", .{
            .root_source_file = b.path("src/ros/bridge.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "commz", .module = commz },
                .{ .name = "r2z", .module = r2z_dep.module("r2z") },
            },
        });
        const ros_tests = b.addTest(.{
            .name = "commz-ros-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/ros.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "commz", .module = commz },
                    .{ .name = "commz_ros", .module = ros_module },
                },
            }),
        });
        const run_ros_tests = b.addRunArtifact(ros_tests);
        run_ros_tests.setEnvironmentVariable("CYCLONEDDS_URI", "");
        const ros_test_step = b.step("test-ros", "Run the optional r2z ROS2 bridge test");
        ros_test_step.dependOn(&run_ros_tests.step);
    }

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
}
