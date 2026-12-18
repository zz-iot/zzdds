const std = @import("std");

// zig/shmem-payloads -- large samples by reference through the writer's
// shared-memory payload segment, across processes, talking to zzdds's
// native Zig API directly. See docs/design/integration-test-tier.md for the
// full scenario spec. Two separate binaries (publisher/subscriber),
// matching zig/cft-reconfigure's and zig/wait-for-historical-data's
// convention.

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zzdds_dep = b.dependency("zzdds", .{ .target = target, .optimize = optimize });
    const zzdds_mod = zzdds_dep.module("zzdds");
    const zzdds_gen = zzdds_dep.module("zzdds_generated");

    const zidl_exe = zzdds_dep.artifact("zidl");
    const zidl_cdr_mod = zzdds_dep.module("zidl_cdr");
    const zidl_bindings_mod = zzdds_dep.module("zidl_bindings");

    const gen_frame = b.addRunArtifact(zidl_exe);
    gen_frame.addArgs(&.{ "-b", "zig", "--split-files", "--plugin", "zzdds", "--plugin-path" });
    gen_frame.addPrefixedFileArg("zzdds=", zzdds_dep.artifact("zidl-gen-zzdds").getEmittedBin());
    gen_frame.addArg("-o");
    const frame_gen_dir = gen_frame.addOutputDirectoryArg("frame-generated");
    gen_frame.addFileArg(b.path("idl/payload_frame.idl"));

    const frame_gen_mod = b.createModule(.{
        .root_source_file = frame_gen_dir.path(b, "payload_frame_zzdds.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = zidl_cdr_mod },
            .{ .name = "zidl_bindings", .module = zidl_bindings_mod },
            .{ .name = "zzdds", .module = zzdds_mod },
        },
    });

    const common_imports = &[_]std.Build.Module.Import{
        .{ .name = "zzdds", .module = zzdds_mod },
        .{ .name = "zzdds_generated", .module = zzdds_gen },
        .{ .name = "frame_gen", .module = frame_gen_mod },
        .{ .name = "zidl_cdr", .module = zidl_cdr_mod },
        .{ .name = "zidl_bindings", .module = zidl_bindings_mod },
    };

    const publisher_exe = b.addExecutable(.{
        .name = "shmem_payloads_publisher",
        .root_module = b.createModule(.{
            .root_source_file = b.path("publisher.zig"),
            .target = target,
            .optimize = optimize,
            .imports = common_imports,
        }),
    });
    publisher_exe.root_module.link_libc = true;
    b.installArtifact(publisher_exe);

    const subscriber_exe = b.addExecutable(.{
        .name = "shmem_payloads_subscriber",
        .root_module = b.createModule(.{
            .root_source_file = b.path("subscriber.zig"),
            .target = target,
            .optimize = optimize,
            .imports = common_imports,
        }),
    });
    subscriber_exe.root_module.link_libc = true;
    b.installArtifact(subscriber_exe);

    const run_publisher_step = b.step("run-publisher", "Run shmem_payloads_publisher (pass extra flags via -- ...)");
    const run_publisher_cmd = b.addRunArtifact(publisher_exe);
    run_publisher_cmd.addPassthruArgs();
    run_publisher_step.dependOn(&run_publisher_cmd.step);

    const run_subscriber_step = b.step("run-subscriber", "Run shmem_payloads_subscriber (pass extra flags via -- ...)");
    const run_subscriber_cmd = b.addRunArtifact(subscriber_exe);
    run_subscriber_cmd.addPassthruArgs();
    run_subscriber_step.dependOn(&run_subscriber_cmd.step);
}
