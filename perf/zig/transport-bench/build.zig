const std = @import("std");

// perf/transport-bench -- latency and throughput of one writer and one
// reader, over whichever transport the zzdds.toml in the working directory
// chooses. See perf/README.md; perf/run_transport_bench.py drives it.

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zzdds_dep = b.dependency("zzdds", .{ .target = target, .optimize = optimize });
    const zzdds_mod = zzdds_dep.module("zzdds");
    const zzdds_gen = zzdds_dep.module("zzdds_generated");

    const zidl_exe = zzdds_dep.artifact("zidl");
    const zidl_cdr_mod = zzdds_dep.module("zidl_cdr");
    const zidl_bindings_mod = zzdds_dep.module("zidl_bindings");

    const gen = b.addRunArtifact(zidl_exe);
    gen.addArgs(&.{ "-b", "zig", "--split-files", "--plugin", "zzdds", "--plugin-path" });
    gen.addPrefixedFileArg("zzdds=", zzdds_dep.artifact("zidl-gen-zzdds").getEmittedBin());
    gen.addArg("-o");
    const gen_dir = gen.addOutputDirectoryArg("bench-generated");
    gen.addFileArg(b.path("idl/bench_sample.idl"));

    const gen_mod = b.createModule(.{
        .root_source_file = gen_dir.path(b, "bench_sample_zzdds.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = zidl_cdr_mod },
            .{ .name = "zidl_bindings", .module = zidl_bindings_mod },
            .{ .name = "zzdds", .module = zzdds_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "transport_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod },
                .{ .name = "zzdds_generated", .module = zzdds_gen },
                .{ .name = "bench_gen", .module = gen_mod },
            },
        }),
    });
    exe.root_module.link_libc = true;
    b.installArtifact(exe);
}
