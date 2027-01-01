const std = @import("std");
const builtin = @import("builtin");

/// Default SDK version. Release packaging overrides it before tagging.
const zzdds_version = @import("build.zig.zon").version;

/// Cargo reads "-zig.X.Y.Z" as a prerelease, which excludes the crate
/// from stable dependency requirements. Keep actual prereleases and -dev.
fn cargoVersion(b: *std.Build, version: []const u8) []const u8 {
    const tag = std.mem.lastIndexOf(u8, version, "-zig.") orelse return version;
    if (std.mem.endsWith(u8, version, "-dev")) return b.fmt("{s}-dev", .{version[0..tag]});
    return version[0..tag];
}

/// Run a test binary, giving it a unique DDS domain via `ZZDDS_TEST_DOMAIN_BASE`.
///
/// `zig build test` runs test binaries as parallel build-graph steps; the
/// participant-creating ones would otherwise all bind domain-0 RTPS ports
/// (SPDP multicast 7400, …) and race for them — a real CI flake, worst on the
/// slow ARM64 / DebugAllocator / TSan lanes. `next` is a per-lane counter
/// (each `zig build <step>` runs one lane's binaries at once). Domains stay
/// below 102: their ports (`7400 + 250*domain` up) then stay below the OS
/// ephemeral ranges (Linux from 32768, Windows and macOS from 49152), where
/// any socket on the machine can take one first. See `test/support/domain.zig`.
fn addTestRun(b: *std.Build, t: *std.Build.Step.Compile, next: *u32) *std.Build.Step.Run {
    if (next.* > 101) @panic("addTestRun: out of test domains below 102");
    const r = b.addRunArtifact(t);
    r.setEnvironmentVariable("ZZDDS_TEST_DOMAIN_BASE", b.fmt("{d}", .{next.*}));
    next.* += 1;
    return r;
}

/// Directories containing `jni.h`/`jni_md.h` for the JDK backing `java_path`
/// (the `java` executable's own path, e.g. from `b.findProgram`). Resolves
/// symlink chains (PATH/update-alternatives-style) back to a real
/// `$JAVA_HOME/bin/java` first. Returns null if not found (e.g. a JRE-only
/// install with no JNI headers) — callers should skip the Java native build,
/// not fail it.
const JniIncludeDirs = struct { base: []const u8, platform: []const u8 };

fn findJniIncludeDir(b: *std.Build, java_path: []const u8) ?JniIncludeDirs {
    const io = b.graph.io;
    const resolved = std.Io.Dir.realPathFileAbsoluteAlloc(io, java_path, b.allocator) catch
        (b.allocator.dupeSentinel(u8, java_path, 0) catch return null);
    const bin_dir = std.fs.path.dirname(resolved) orelse return null;
    const java_home = std.fs.path.dirname(bin_dir) orelse return null;
    const base = std.fs.path.join(b.allocator, &.{ java_home, "include" }) catch return null;
    const platform_name = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "win32",
        else => return null,
    };
    const platform = std.fs.path.join(b.allocator, &.{ base, platform_name }) catch return null;
    const jni_h = std.fs.path.join(b.allocator, &.{ base, "jni.h" }) catch return null;
    std.Io.Dir.cwd().access(io, jni_h, .{}) catch return null;
    return .{ .base = base, .platform = platform };
}

fn findPythonIncludeDir(b: *std.Build, python_path: []const u8) ?[]const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(
        &.{ python_path, "-B", "-c", "import sysconfig; print(sysconfig.get_path('include'))" },
        &code,
        .ignore,
    ) catch return null;
    if (code != 0) return null;
    const inc = std.mem.trim(u8, out, " \r\n\t");
    if (inc.len == 0) return null;
    const py_h = std.fs.path.join(b.allocator, &.{ inc, "Python.h" }) catch return null;
    std.Io.Dir.cwd().access(b.graph.io, py_h, .{}) catch return null;
    return inc;
}

const PythonMultiarchPyconfig = struct {
    rel_path: []const u8,
    abs_path: []const u8,
};

/// On Debian/Ubuntu multiarch Python installations, `/usr/include/pythonX.Y/pyconfig.h`
/// forwards to `<multiarch>/pythonX.Y/pyconfig.h`. When cross-version building for an
/// older glibc (e.g. `-Dtarget=x86_64-linux-gnu.2.28`), Zig omits host `/usr/include`
/// so Zig's bundled glibc headers stay in effect; stage only that single `pyconfig.h`
/// into an isolated include dir so `#include <x86_64-linux-gnu/pythonX.Y/pyconfig.h>`
/// resolves without exposing host glibc headers.
fn findPythonMultiarchPyconfig(b: *std.Build, python_path: []const u8) ?PythonMultiarchPyconfig {
    var code: u8 = 0;
    const out = b.runAllowFail(
        &.{
            python_path,
            "-B",
            "-c",
            "import os, sysconfig; inc = sysconfig.get_path('include') or ''; ma = sysconfig.get_config_var('MULTIARCH') or ''; ver = os.path.basename(inc); rel = f'{ma}/{ver}/pyconfig.h' if (ma and ver) else ''; cand = os.path.join(os.path.dirname(inc), rel) if rel else ''; print(f'{rel}\\n{cand}' if (cand and os.path.isfile(cand)) else '')",
        },
        &code,
        .ignore,
    ) catch return null;
    if (code != 0) return null;
    const trimmed = std.mem.trim(u8, out, " \r\n\t");
    if (trimmed.len == 0) return null;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    const rel = std.mem.trim(u8, it.next() orelse return null, " \r\n\t");
    const abs = std.mem.trim(u8, it.next() orelse return null, " \r\n\t");
    if (rel.len == 0 or abs.len == 0) return null;
    return .{ .rel_path = rel, .abs_path = abs };
}

fn findPythonWindowsLib(b: *std.Build, python_path: []const u8) ?[]const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(
        &.{
            python_path,
            "-B",
            "-c",
            "import os, sys; p = os.path.join(sys.base_prefix, 'libs', 'python3.lib'); print(p if os.path.isfile(p) else '')",
        },
        &code,
        .ignore,
    ) catch return null;
    if (code != 0) return null;
    const lib = std.mem.trim(u8, out, " \r\n\t");
    return if (lib.len > 0) lib else null;
}

// C++ entity-wrapper overrides for every `--cpp-generate-impl` pass that is
// compiled against include/zzdds_cpp.hpp (the installed binding and the C++
// binding smoke tests). Both the dcps.idl and the zzdds.idl pass need them:
// the zzdds.idl pass's create_datawriter_ex/create_datareader_ex and its
// extended-listener bridges wrap DDS_DataWriter/DDS_DataReader handles too,
// and must produce the same *Support object the dcps.idl pass caches for that
// entity (a base DDS::*Impl there would replace the cached wrapper and hand
// callbacks a different object than the application holds).
const cpp_impl_override_args = [_][]const u8{
    "--cpp-impl-override",       "DDS::Topic=::zzdds::detail::TopicSupport",
    "--cpp-impl-override",       "DDS::DataWriter=::zzdds::detail::DataWriterSupport",
    "--cpp-impl-override",       "DDS::DataReader=::zzdds::detail::DataReaderSupport",
    "--cpp-impl-override",       "DDS::Publisher=::zzdds::detail::PublisherSupport",
    "--cpp-impl-override",       "DDS::Subscriber=::zzdds::detail::SubscriberSupport",
    "--cpp-impl-override",       "DDS::ContentFilteredTopic=::zzdds::detail::ContentFilteredTopicSupport",
    "--cpp-impl-override",       "DDS::DomainParticipant=::zzdds::detail::DomainParticipantSupport",
    // Keeps each attached condition alive while it stays attached.
    "--cpp-impl-override",       "DDS::WaitSet=::zzdds::detail::WaitSetSupport",
    "--cpp-impl-include",        "zzdds_cpp.hpp",
    // Wrappers of deleted entities are dropped and retired (src/c_abi/extensions.zig).
    "--handle-retire-hook",      "zzdds_handle_retire",
    "--handle-retire-query",     "zzdds_handle_retire_is_retired",
    // A listener that throws, or whose arguments cannot be built, is reported
    // (docs/design/concurrency/listeners.md#binding-boundary-and-ownership).
    "--listener-failure-report", "zzdds_listener_invocation_failed",
};

fn typesupportModule(b: *std.Build, package: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, codec: *std.Build.Module) *std.Build.Module {
    const header = b.addTranslateC(.{
        .root_source_file = package.path(b, "include/zidl_typesupport.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    return b.createModule(.{
        .root_source_file = package.path(b, "src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zidl_cdr", .module = codec }, .{ .name = "zidl_typesupport_c", .module = header.createModule() } },
    });
}

// Development override replaces generator, runtime and package sources together.
const ZidlSource = struct {
    b: *std.Build,
    dependency: *std.Build.Dependency,
    source: ?[]const u8,
    fn path(self: @This(), sub: []const u8) std.Build.LazyPath {
        if (self.source) |root| return .{ .cwd_relative = std.fs.path.join(self.b.allocator, &.{ root, sub }) catch @panic("OOM") };
        return self.dependency.path(sub);
    }
};
const JavaCdr = struct { jar: std.Build.LazyPath };

fn javaCdrRuntime(b: *std.Build, source: ZidlSource) ?JavaCdr {
    b.dependOnDirectoryContents(source.path("packages"));
    const script_path = if (source.source) |root|
        std.fs.path.join(b.allocator, &.{ root, "packages/zidl-cdr-java/build.py" }) catch @panic("OOM")
    else
        source.dependency.builder.root.joinString(b.allocator, "packages/zidl-cdr-java/build.py") catch @panic("OOM");
    const package_dir = std.fs.path.dirname(script_path) orelse unreachable;
    std.Io.Dir.cwd().access(b.graph.io, package_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => @panic("cannot inspect zidl Java runtime package"),
    };
    b.dependOnDirectoryContents(source.path("packages/zidl-cdr-java"));
    // Pre-runtime zidl releases generate inline codecs and need no JAR.
    std.Io.Dir.cwd().access(b.graph.io, script_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => @panic("cannot inspect zidl Java runtime sources"),
    };
    const python = b.findProgram(.{ .names = &.{ "python3", "python" } }) orelse "python3";
    const javac = b.findProgram(.{ .names = &.{"javac"} }) orelse "javac";
    const build_jar = b.addSystemCommand(&.{python});
    build_jar.addFileArg(source.path("packages/zidl-cdr-java/build.py"));
    build_jar.addArgs(&.{ "build", "--javac", javac, "--output" });
    const jar = build_jar.addOutputFileArg("zidl-cdr-java.jar");
    build_jar.addFileInput(source.path("packages/zidl-cdr-java/src/main/java/io/zidl/cdr/Cdr.java"));
    build_jar.addFileInput(source.path("build.zig.zon"));
    build_jar.addFileInput(source.path("LICENSE"));
    const install = b.addInstallFile(jar, "share/java/zidl-cdr-java.jar");
    b.getInstallStep().dependOn(&install.step);
    return .{ .jar = jar };
}

const Runtime = struct { codec: *std.Build.Module, bindings: *std.Build.Module };

fn runtimeModules(b: *std.Build, source: ZidlSource, dependency: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, sanitize_thread: bool) Runtime {
    if (source.source == null) return .{ .codec = dependency.module("zidl_cdr"), .bindings = dependency.module("zidl_bindings") };
    const codec = b.createModule(.{ .root_source_file = source.path("packages/zidl-cdr/src/root.zig"), .target = target, .optimize = optimize, .sanitize_thread = sanitize_thread });
    const bindings = b.createModule(.{ .root_source_file = source.path("packages/zidl-bindings/src/root.zig"), .target = target, .optimize = optimize, .sanitize_thread = sanitize_thread, .imports = &.{.{ .name = "zidl_cdr", .module = codec }} });
    return .{ .codec = codec, .bindings = bindings };
}

fn cdrLibrary(b: *std.Build, source: ZidlSource, codec: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, sanitize_thread: bool) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .root_source_file = source.path("packages/zidl-cdr/src/shared_primitives.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .link_libc = true,
        .sanitize_c = .off,
        .stack_protector = false,
        .imports = &.{.{ .name = "zidl_cdr", .module = codec }},
    });
    mod.addCSourceFile(.{ .file = source.path("packages/zidl-cdr/src/zidl_cdr.c"), .flags = &.{"-std=c99"} });
    mod.addIncludePath(source.path("packages/zidl-cdr/include"));
    const lib = b.addLibrary(.{ .name = "zidl_cdr", .linkage = .static, .root_module = mod, .use_llvm = if (sanitize_thread) true else null });
    // As zidl's own c_api_build.zig: no UBSan runtime, which nothing references
    // with sanitize_c off and whose directives MSVC warns about (LNK4229).
    lib.bundle_compiler_rt = true;
    return lib;
}

fn linkCdr(module: *std.Build.Module, library: *std.Build.Step.Compile) void {
    module.sanitize_thread = library.root_module.sanitize_thread;
    module.linkLibrary(library);
}

fn localZidl(b: *std.Build, source: ZidlSource, host: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const xtypes = b.createModule(.{ .root_source_file = source.path("packages/zidl-xtypes/src/root.zig"), .target = host, .optimize = optimize });
    const compiler = b.createModule(.{ .root_source_file = source.path("src/root.zig"), .target = host, .optimize = optimize, .imports = &.{.{ .name = "zidl_xtypes", .module = xtypes }} });
    const options = b.addOptions();
    options.addOption([]const u8, "version_string", "zidl local-development override");
    return b.addExecutable(.{ .name = "zidl", .root_module = b.createModule(.{
        .root_source_file = source.path("src/main.zig"),
        .target = host,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zidl", .module = compiler }, .{ .name = "build_options", .module = options.createModule() } },
    }) });
}

pub fn build(b: *std.Build) void {
    // A native macOS target otherwise inherits the build host's current OS
    // version (for example 26.6.2), making release dylibs unusable to consumers
    // targeting an older supported macOS. Zig 0.16 itself requires macOS 13,
    // so use that as the default deployment floor unless the caller supplied
    // an explicit minimum in -Dtarget.
    var target_query = b.standardTargetOptionsQueryOnly(.{});
    const initially_resolved_target = b.resolveTargetQuery(target_query);
    if (initially_resolved_target.result.os.tag == .macos and target_query.os_version_min == null) {
        target_query.os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } };
    }
    const target = b.resolveTargetQuery(target_query);
    const optimize = b.standardOptimizeOption(.{});
    const sanitize_thread = b.option(bool, "sanitize-thread", "Enable ThreadSanitizer") orelse false;
    const config_authoring = b.option(bool, "config-authoring", "Use the shared runtime config reader (false selects legacy applyToml)") orelse true;
    const debug_allocator = b.option(bool, "debug-allocator", "Route the default (allocator=NULL) factory allocation path through std.heap.DebugAllocator instead of std.heap.c_allocator, for fast attributable double-free/UAF diagnostics") orelse false;
    const debug_allocator_stack_traces = b.option(bool, "debug-allocator-stack-traces", "With -Ddebug-allocator, record a stack trace on every allocation and free, so its reports show where memory was allocated and freed. Turning it off keeps every check and is much faster under many threads (default: true)") orelse true;

    // ── Dependencies ──────────────────────────────────────────────────────────

    const zidl_source = b.option([]const u8, "zidl-source", "Absolute local zidl checkout; replaces generator/runtime/package sources together");
    if (zidl_source) |path| if (!std.fs.path.isAbsolute(path)) @panic("-Dzidl-source must be absolute");
    const zidl_dep = ZidlSource{ .b = b, .source = zidl_source, .dependency = b.dependency("zidl", .{
        .target = target,
        .optimize = optimize,
        .@"sanitize-thread" = sanitize_thread,
    }) };
    // Code generation runs on the build host, even when DDS targets another OS.
    // Keep the target runtime from zidl_dep; the compiler has its own host graph.
    // Both tools also ship in the SDK and wheels. Use the host architecture's
    // baseline CPU (and macOS 13 deployment floor on macOS) so users don't need
    // the build runner's instruction set or OS version.
    var tool_host_query: std.Target.Query = .{ .cpu_model = .baseline };
    if (builtin.os.tag == .macos) {
        tool_host_query.os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } };
    }
    const tool_host = b.resolveTargetQuery(tool_host_query);
    const zidl_tool_dep = b.dependency("zidl", .{
        .target = tool_host,
        .optimize = optimize,
        .@"sanitize-thread" = sanitize_thread,
    });
    const zidl_exe = if (zidl_source != null) localZidl(b, zidl_dep, tool_host, optimize) else zidl_tool_dep.artifact("zidl");
    const runtime = runtimeModules(b, zidl_dep, zidl_dep.dependency, target, optimize, sanitize_thread);

    // Re-export the same modules so downstream code shares types and registries.
    b.modules.put(b.graph.arena, b.dupe("zidl_cdr"), runtime.codec) catch @panic("OOM");
    b.modules.put(b.graph.arena, b.dupe("zidl_bindings"), runtime.bindings) catch @panic("OOM");
    b.installArtifact(zidl_exe);

    const zidl_plugin_exe = b.addExecutable(.{
        .name = "zidl-gen-zzdds",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zidl_plugin/main.zig"),
            .target = tool_host,
            .optimize = optimize,
        }),
    });
    b.installArtifact(zidl_plugin_exe);

    // ── Language binding flags ────────────────────────────────────────────────
    //
    // Declared early because they affect what gets generated for dcps.idl.
    // Zig is always generated (it is the native runtime, not a binding).
    // Other bindings are opt-in.  Python, .NET, and Rust zig-ffi are not yet
    // implemented; their flags are noted here for when they arrive — each will
    // also set need_c_abi since they call into the C ABI layer.

    const c_binding = b.option(bool, "c-binding", "Generate C language binding (dcps.h + libzzdds)") orelse false;
    const cpp_binding = b.option(bool, "cpp-binding", "Generate C++ language binding (implies -Dc-binding)") orelse false;
    const java_binding = b.option(bool, "java-binding", "Generate Java language binding") orelse false;
    const python_binding = b.option(bool, "python-binding", "Generate Python 3.11+ abi3 language binding") orelse false;
    const rust_binding = b.option(bool, "rust-binding", "Generate Rust language binding") orelse false;
    const package_version = b.option([]const u8, "release-version", "Override version embedded in built SDK artifacts (defaults to build.zig.zon)") orelse zzdds_version;
    // const dotnet_binding = b.option(bool, "dotnet-binding", ...) orelse false;  // TODO

    // C ABI layer is a shared prerequisite for C, C++, Java, Python, .NET, Rust
    // — Java's JNI, Python's abi3, and Rust FFI link against libzzdds/dcps.h the same way C/C++ do.
    const need_c_abi = c_binding or cpp_binding or java_binding or python_binding or rust_binding;
    const cdr_lib = if (need_c_abi) cdrLibrary(b, zidl_dep, runtime.codec, target, optimize, sanitize_thread) else null;

    // Hoisted out of the `if (need_c_abi)` block below so the Java binding
    // section (which needs `need_c_abi` too, but is declared later in this
    // file) can reuse the same generated dcps.h dir and libzzdds Compile step
    // instead of stamping out its own redundant copies.
    var gen_c_dir_for_reuse: ?std.Build.LazyPath = null;
    var gen_zzdds_c_dir_for_reuse: ?std.Build.LazyPath = null;
    var zzdds_lib_for_reuse: ?*std.Build.Step.Compile = null;
    // The Java binding smoke test (below) needs to wait for libzzdds itself
    // to actually be installed next to libzzdds_jni -- see that step's own
    // comment for why.
    var zzdds_lib_install_step: ?*std.Build.Step = null;

    // ── Code generation: idl/dcps.idl → generated/dcps.zig ───────────────────

    const gen_dir = "zzdds-generated";
    const dcps_idl = b.path("idl/dcps.idl");

    // Run zidl to generate Zig bindings for the DCPS IDL.
    // Output goes into the build cache (not checked in).
    // Argument order: zidl -b zig ... -o <output_dir> <input.idl>
    const gen_dcps = b.addRunArtifact(zidl_exe);
    gen_dcps.addArgs(&.{
        "-b",                    "zig",
        "--generate-interfaces", "--split-files",
    });
    // pub export fn callconv(.c) wrappers are only needed when building a C-ABI
    // binding; skip them for pure-Zig builds to avoid unused symbol overhead.
    //
    // --zig-generate-c-api-cdr-allocator: opt-in companion flag (default off
    // in zidl, since plain --zig-generate-c-api must stay dependency-free for
    // consumers that only link zidl_bindings — see zidl PR #45's Greptile finding).
    // zzdds always passes it alongside --zig-generate-c-api because it
    // already links libzidl_cdr unconditionally in this same need_c_abi
    // block (see zidl_cdr_lib below) for C/C++ CDR decode, so there's no
    // added dependency cost here — only the correctness fix (generated
    // frees route through the same registered allocator instead of a
    // hardcoded default).
    if (need_c_abi) gen_dcps.addArgs(&.{ "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator" });
    // The generated statics and constructors (DomainParticipantFactory.get_instance,
    // WaitSet.create, ...) call zzdds's provider, `zidl_provider` in src/root.zig.
    // Every generated module below therefore imports the zzdds module rooted at
    // src/root.zig that uses it as "zzdds_provider", and each such zzdds module
    // has generated modules of its own: a file belongs to only one module.
    gen_dcps.addArgs(&.{ "--zig-provider-module", "zzdds_provider" });
    gen_dcps.addArg("-o");
    // addOutputDirectoryArg injects the cache-managed output path as the next arg.
    const gen_output_dir = gen_dcps.addOutputDirectoryArg(gen_dir);
    gen_dcps.addFileArg(dcps_idl);

    // Build a module from the generated root file (dcps.zig re-exports all modules).
    // Exposed as a public module so external packages (e.g. dds-rtps shape_main) can
    // import DDS QoS types without duplicating the IDL code-generation step.
    const generated_dcps_mod = b.addModule("zzdds_generated", .{
        .root_source_file = gen_output_dir.path(b, "dcps.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime.codec },
            .{ .name = "zidl_bindings", .module = runtime.bindings },
        },
    });

    const builtin_types = b.option(bool, "builtin-types", "Include the DDS-XTypes built-in types DDS::String, DDS::KeyedString, DDS::Bytes and DDS::KeyedBytes, registered with every participant when it is enabled (default: true)") orelse true;

    // ── Code generation: idl/builtin_types.idl → the built-in types ──────────
    //
    // DDS::String, KeyedString, Bytes and KeyedBytes (DDS-XTypes 1.3 §7.6.5),
    // with the plugin's typed TypeSupport, DataWriter and DataReader. Each
    // zzdds module below imports its own copy (addBuiltinTypes): the factory
    // registers them on each participant it creates.
    const gen_builtin = b.addRunArtifact(zidl_exe);
    gen_builtin.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
    gen_builtin.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
    gen_builtin.addArg("-o");
    const gen_builtin_dir = gen_builtin.addOutputDirectoryArg("zzdds-builtin-types");
    gen_builtin.addFileArg(b.path("idl/builtin_types.idl"));
    // Their C++ binding: headers installed to include/, sources to src/ for
    // the application to compile, as dcps_impl.cpp is.
    const gen_builtin_cpp_dir: ?std.Build.LazyPath = if (builtin_types and cpp_binding) blk: {
        const gen = b.addRunArtifact(zidl_exe);
        gen.addArgs(&.{ "-b", "cpp", "--plugin", "zzdds", "--plugin-path" });
        gen.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
        gen.addArg("-o");
        const dir = gen.addOutputDirectoryArg("zzdds-builtin-types-cpp");
        gen.addFileArg(b.path("idl/builtin_types.idl"));
        break :blk dir;
    } else null;

    // ── Code generation: idl/zzdds.idl → generated/zzdds.zig ─────────────────
    //
    // Generates vendor-extension types (DomainParticipantConfig, etc.).
    // --single-file: avoids root/module filename collision (stem == module == "zzdds")
    // --no-typesupport/--no-typeobject-support: vendor structs need no DDS scaffolding
    // Output goes into its own directory; a build-generated DDS.zig shim below
    // resolves @import("DDS.zig") back to the generated DCPS module.

    const gen_zzdds_vendor = b.addRunArtifact(zidl_exe);
    gen_zzdds_vendor.addArgs(&.{
        "-b",                         "zig",
        "--generate-interfaces",      "--single-file",
        "--no-typesupport",           "--no-typeobject-support",
        "--zig-generate-toml-config",
    });
    // See the matching comment on gen_dcps's --zig-generate-c-api above.
    if (config_authoring) gen_zzdds_vendor.addArg("--zig-generate-authoring");
    if (need_c_abi) gen_zzdds_vendor.addArgs(&.{ "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator" });
    gen_zzdds_vendor.addArgs(&.{ "--zig-provider-module", "zzdds_provider" });
    gen_zzdds_vendor.addArg("-o");
    const gen_zzdds_output_dir = gen_zzdds_vendor.addOutputDirectoryArg("zzdds-generated-ext");
    gen_zzdds_vendor.addFileArg(b.path("idl/zzdds.idl"));

    const gen_zzdds_module_files = b.addWriteFiles();
    const generated_zzdds_root = gen_zzdds_module_files.addCopyFile(
        gen_zzdds_output_dir.path(b, "zzdds.zig"),
        "zzdds.zig",
    );
    // DDS.zig shim: re-exports the subset of DDS types referenced by idl/zzdds.idl.
    // When a new DDS type is added to the extension IDL, add it here too or the
    // generated zzdds.zig will fail to compile with an opaque "unknown identifier"
    // error rather than a diagnostic pointing to this file.
    _ = gen_zzdds_module_files.add("DDS.zig",
        \\const Generated = @import("zzdds_generated").DDS;
        \\
        \\pub const DataReader = Generated.DataReader;
        \\pub const DataReaderListener = Generated.DataReaderListener;
        \\pub const DataReaderQos = Generated.DataReaderQos;
        \\pub const DataWriter = Generated.DataWriter;
        \\pub const DataWriterListener = Generated.DataWriterListener;
        \\pub const DataWriterQos = Generated.DataWriterQos;
        \\pub const Publisher = Generated.Publisher;
        \\pub const Subscriber = Generated.Subscriber;
        \\pub const ContentFilteredTopic = Generated.ContentFilteredTopic;
        \\pub const StringSeq = Generated.StringSeq;
        \\pub const DomainId_t = Generated.DomainId_t;
        \\pub const DomainParticipant = Generated.DomainParticipant;
        \\pub const DomainParticipantListener = Generated.DomainParticipantListener;
        \\pub const DomainParticipantFactory = Generated.DomainParticipantFactory;
        \\pub const DomainParticipantQos = Generated.DomainParticipantQos;
        \\pub const DomainParticipantFactoryQos = Generated.DomainParticipantFactoryQos;
        \\pub const Duration_t = Generated.Duration_t;
        \\pub const DurabilityQosPolicyKind = Generated.DurabilityQosPolicyKind;
        \\pub const DurabilityQosPolicyKind_fromString = Generated.DurabilityQosPolicyKind_fromString;
        \\pub const HistoryQosPolicyKind = Generated.HistoryQosPolicyKind;
        \\pub const HistoryQosPolicyKind_fromString = Generated.HistoryQosPolicyKind_fromString;
        \\pub const InstanceHandle_t = Generated.InstanceHandle_t;
        \\pub const LivelinessChangedStatus = Generated.LivelinessChangedStatus;
        \\pub const LivelinessLostStatus = Generated.LivelinessLostStatus;
        \\pub const OfferedDeadlineMissedStatus = Generated.OfferedDeadlineMissedStatus;
        \\pub const OfferedIncompatibleQosStatus = Generated.OfferedIncompatibleQosStatus;
        \\pub const PublicationMatchedStatus = Generated.PublicationMatchedStatus;
        \\pub const ReliabilityQosPolicyKind = Generated.ReliabilityQosPolicyKind;
        \\pub const ReliabilityQosPolicyKind_fromString = Generated.ReliabilityQosPolicyKind_fromString;
        \\pub const RequestedDeadlineMissedStatus = Generated.RequestedDeadlineMissedStatus;
        \\pub const RequestedIncompatibleQosStatus = Generated.RequestedIncompatibleQosStatus;
        \\pub const ReturnCode_t = Generated.ReturnCode_t;
        \\pub const SampleLostStatus = Generated.SampleLostStatus;
        \\pub const SampleRejectedStatus = Generated.SampleRejectedStatus;
        \\pub const StatusCondition = Generated.StatusCondition;
        \\pub const StatusMask = Generated.StatusMask;
        \\pub const SubscriptionMatchedStatus = Generated.SubscriptionMatchedStatus;
        \\pub const Topic = Generated.Topic;
        \\pub const TopicDescription = Generated.TopicDescription;
        \\
    );
    const generated_zzdds_mod = b.addModule("zzdds_ext_generated", .{
        .root_source_file = generated_zzdds_root,
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime.codec },
            .{ .name = "zidl_bindings", .module = runtime.bindings },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod },
        },
    });

    // ── Code generation: idl/rtps_discovery.idl → generated/rtps_discovery.zig ─
    //
    // Generates PL_CDR serialize/deserialize for SPDP/SEDP discovery types.
    // --zig-pl-cdr:             emit serializePlCdr / deserializeFromPlCdr
    // --no-typesupport:         omit DataWriter/DataReader/TypeSupport scaffolding
    // --no-typeobject-support:  omit XTypes TypeObject/TypeIdentifier constants
    // --split-files:            one file per top-level module (here: single flat file)

    const rtps_disc_idl = b.path("idl/rtps_discovery.idl");

    const gen_rtps_disc = b.addRunArtifact(zidl_exe);
    gen_rtps_disc.addArgs(&.{
        "-b",                      "zig",
        "--zig-pl-cdr",            "--no-typesupport",
        "--no-typeobject-support", "--split-files",
        "-o",
    });
    const gen_rtps_disc_dir = gen_rtps_disc.addOutputDirectoryArg("zzdds-generated-rtps-disc");
    gen_rtps_disc.addFileArg(rtps_disc_idl);

    const generated_rtps_disc_mod = b.createModule(.{
        .root_source_file = gen_rtps_disc_dir.path(b, "rtps_discovery.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime.codec },
            .{ .name = "zidl_bindings", .module = runtime.bindings },
        },
    });

    // ── Code generation: idl/broker_wire.idl → broker_wire.zig ──────────────
    //
    // The provisional broker control schema. --generate-views adds the borrowed
    // View types src/broker/wire.zig decodes into, so no decode reserves the
    // schema's sequence ceilings (docs/design/broker/wire.md).
    const gen_broker = b.addRunArtifact(zidl_exe);
    gen_broker.addArgs(&.{ "-b", "zig", "--no-typeobject-support", "--generate-views", "-o" });
    const gen_broker_dir = gen_broker.addOutputDirectoryArg("zzdds-generated-broker");
    gen_broker.addFileArg(b.path("idl/broker_wire.idl"));
    const broker_gen_path = gen_broker_dir.path(b, "broker_wire.zig");
    const generated_broker_mod = b.createModule(.{
        .root_source_file = broker_gen_path,
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime.codec },
            .{ .name = "zidl_bindings", .module = runtime.bindings },
        },
    });

    // ── Build-time feature flags ──────────────────────────────────────────────

    const freestanding = target.result.os.tag == .freestanding;
    const constrained_profile = b.option(bool, "constrained-profile", "Use constrained MCU stack and buffer defaults (default: true on freestanding, false on hosted)") orelse freestanding;
    const rtps_scratch_size = b.option(usize, "rtps-scratch-size", "MessageBuilder stack scratch bytes (default: 1536 constrained, 6144 hosted)") orelse if (constrained_profile) @as(usize, 1536) else @as(usize, 6144);
    const rtps_max_iovecs = b.option(usize, "rtps-max-iovecs", "MessageBuilder max gather iovecs (default: 32 constrained, 128 hosted)") orelse if (constrained_profile) @as(usize, 32) else @as(usize, 128);
    const max_flattened_send = b.option(usize, "max-flattened-send", "Transport.sendGather stack fallback ceiling in bytes (default: 2048 constrained, 65536 hosted)") orelse if (constrained_profile) @as(usize, 2048) else @as(usize, 65536);

    const ipv4 = b.option(bool, "ipv4", "Include IPv4 UDP transport (default: true)") orelse true;
    const ipv6 = b.option(bool, "ipv6", "Include IPv6 UDP transport (default: true)") orelse !freestanding;
    const interface_monitor = b.option(bool, "interface-monitor", "Include interface change monitoring; if false, interfaces are enumerated once at startup (default: true on hosted, false on freestanding)") orelse !freestanding;
    const wire_trace = b.option(bool, "wire-trace", "Include the RTPS wire trace; each participant's config chooses what is traced and where (default: false)") orelse false;

    const xtypes = b.option(bool, "xtypes", "Include partial DDS-XTypes support: DataRepresentationQosPolicy, PID_TYPE_INFORMATION and PID_TYPE_CONSISTENCY in SEDP, matching on types, and the TypeLookup service unless -Dtype-lookup=false (default: true)") orelse true;
    const type_lookup = b.option(bool, "type-lookup", "Include the DDS-XTypes TypeLookup service, server and client, and matching on types it fetches; each participant's config can still turn it off. Requires -Dxtypes (default: the -Dxtypes setting)") orelse xtypes;
    if (type_lookup and !xtypes) @panic("-Dtype-lookup needs -Dxtypes");
    const dynamic_types = b.option(bool, "dynamic-types", "Include the DDS-XTypes type model built from complete TypeObjects, and reading filtered fields from serialized samples through it; each participant's config can still turn it off. Requires -Dxtypes (default: the -Dxtypes setting)") orelse xtypes;
    if (dynamic_types and !xtypes) @panic("-Ddynamic-types needs -Dxtypes");
    const content_subscription_profile = b.option(bool, "content-subscription-profile", "Enable Content-Subscription profile parser/evaluator for ContentFilteredTopic and QueryCondition; MultiTopic not implemented (DDS v1.4 Annex A, default: true)") orelse true;

    // `build_options_lib` is `build_options` for libzzdds itself, which alone
    // may compile the codec's C ABI in (see cdr_exports_in_library below).
    const build_options = b.addOptions();
    const build_options_lib = b.addOptions();
    for ([_]*std.Build.Step.Options{ build_options, build_options_lib }) |opts| {
        opts.addOption(bool, "config_authoring", config_authoring);
        opts.addOption(bool, "constrained_profile", constrained_profile);
        opts.addOption(usize, "rtps_scratch_size", rtps_scratch_size);
        opts.addOption(usize, "rtps_max_iovecs", rtps_max_iovecs);
        opts.addOption(usize, "max_flattened_send", max_flattened_send);
        opts.addOption(bool, "ipv4", ipv4);
        opts.addOption(bool, "ipv6", ipv6);
        opts.addOption(bool, "interface_monitor", interface_monitor);
        opts.addOption(bool, "wire_trace", wire_trace);
        opts.addOption(bool, "xtypes", xtypes);
        opts.addOption(bool, "type_lookup", type_lookup);
        opts.addOption(bool, "dynamic_types", dynamic_types);
        opts.addOption(bool, "builtin_types", builtin_types);
        opts.addOption(bool, "content_subscription_profile", content_subscription_profile);
        opts.addOption(bool, "debug_allocator", debug_allocator);
        opts.addOption(bool, "debug_allocator_stack_traces", debug_allocator_stack_traces);
        // Whether the codec's C ABI (zidl_cdr_set_allocator and friends) is linked.
        opts.addOption(bool, "c_abi", need_c_abi);
    }
    // A ThreadSanitizer build is position-independent *executable* code, so
    // Zig gives the codec archive's thread-locals local-exec TLS, which a
    // shared library cannot link ("relocation R_X86_64_TPOFF32 ... cannot be
    // used with -shared"). libzzdds then compiles the codec's C ABI in itself
    // instead of linking the archive; executables still link the archive.
    const cdr_exports_in_library = sanitize_thread;
    build_options.addOption(bool, "cdr_exports_in_library", false);
    build_options_lib.addOption(bool, "cdr_exports_in_library", cdr_exports_in_library);
    // Pass ZZDDS_XTYPES preprocessor define to zidl so dcps.idl gates XTypes
    // content (DataRepresentationQosPolicy and its uses) at code-generation time.
    if (xtypes) gen_dcps.addArgs(&.{ "-D", "ZZDDS_XTYPES" });

    // ── Zenzen DDS library ──────────────────────────────────────────────────────

    // Opt in to the ABI helpers from the pinned zidl release. Local overrides
    // remain available for cross-project development, sharing the host runtime.
    const typesupport_override = b.option([]const u8, "typesupport-package", "Absolute path to an alternate zidl-typesupport package");
    const typesupport_enabled = b.option(bool, "typesupport-library", "Enable experimental loadable typesupport") orelse (typesupport_override != null);
    const typesupport_package: std.Build.LazyPath = if (typesupport_override) |path| blk: {
        if (!std.fs.path.isAbsolute(path)) @panic("-Dtypesupport-package must be absolute");
        break :blk .{ .cwd_relative = path };
    } else zidl_dep.path("packages/zidl-typesupport");
    for ([_]*std.Build.Step.Options{ build_options, build_options_lib }) |opts| opts.addOption(bool, "typesupport_library", typesupport_enabled);
    const resource_authoring = b.option(bool, "resource-authoring", "Enable experimental strict TOML resources") orelse false;
    const resources_enabled = b.option(bool, "resource-construction", "Enable experimental programmatic DDS resource construction") orelse resource_authoring;
    if (resource_authoring and !resources_enabled) @panic("resource authoring requires resource construction");
    for ([_]*std.Build.Step.Options{ build_options, build_options_lib }) |opts| {
        opts.addOption(bool, "resource_authoring", resource_authoring);
        opts.addOption(bool, "resource_construction", resources_enabled);
    }
    const typesupport_dynamic = b.option(bool, "typesupport-dynamic", "Include OS dynamic loading (disable for static providers only)") orelse true;
    for ([_]*std.Build.Step.Options{ build_options, build_options_lib }) |opts| opts.addOption(bool, "typesupport_dynamic", typesupport_dynamic);
    const typesupport_mod = if (typesupport_enabled)
        typesupportModule(b, typesupport_package, target, optimize, runtime.codec)
    else
        null;

    const zzdds_mod = b.addModule("zzdds", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime.codec },
            .{ .name = "zidl_bindings", .module = runtime.bindings },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod },
            .{ .name = "zzdds_ext_generated", .module = generated_zzdds_mod },
            .{ .name = "zzdds_disc_generated", .module = generated_rtps_disc_mod },
            .{ .name = "zzdds_broker_generated", .module = generated_broker_mod },
        },
    });
    zzdds_mod.addOptions("build_options", build_options);
    generated_dcps_mod.addImport("zzdds_provider", zzdds_mod);
    if (builtin_types) addBuiltinTypes(b, gen_builtin_dir, zzdds_mod);
    generated_zzdds_mod.addImport("zzdds_provider", zzdds_mod);
    if (typesupport_mod) |ts| {
        zzdds_mod.addImport("zidl_typesupport", ts);
        // Downstream linked providers must use this exact ABI/runtime module.
        b.modules.put(b.graph.arena, b.dupe("zidl_typesupport"), ts) catch @panic("OOM");
    }
    zzdds_mod.link_libc = !freestanding;
    if (freestanding) zzdds_mod.single_threaded = true;
    var resource_authoring_source: ?std.Build.LazyPath = null;
    if (resource_authoring) {
        const gen = b.addRunArtifact(zidl_exe);
        gen.addArgs(&.{ "-b", "zig", "--single-file", "--zig-generate-authoring", "--no-typesupport", "--no-typeobject-support", "-o" });
        const output = gen.addOutputDirectoryArg("resource-authoring");
        gen.addFileArg(b.path("idl/resources/resource_authoring.idl"));
        resource_authoring_source = output.path(b, "resource_authoring.zig");
        const schema = b.createModule(.{
            .root_source_file = resource_authoring_source.?,
            .target = target,
            .optimize = optimize,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtime.codec }, .{ .name = "zidl_bindings", .module = runtime.bindings } },
        });
        zzdds_mod.addImport("resource_authoring_generated", schema);
    }

    if (need_c_abi) {
        linkCdr(zzdds_mod, cdr_lib.?);
        zzdds_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
    }
    if (target.result.os.tag == .windows) {
        zzdds_mod.linkSystemLibrary("ws2_32", .{});
        zzdds_mod.linkSystemLibrary("bcryptprimitives", .{});
        zzdds_mod.linkSystemLibrary("advapi32", .{});
    }

    // ── gen-only step (debug code generation output) ──────────────────────────

    const gen_only_step = b.step("gen-only", "Run zidl code generation only");
    gen_only_step.dependOn(&gen_dcps.step);
    gen_only_step.dependOn(&gen_zzdds_vendor.step);
    gen_only_step.dependOn(&gen_rtps_disc.step);
    if (builtin_types) gen_only_step.dependOn(&gen_builtin.step);

    // ── C language binding ────────────────────────────────────────────────────

    const binding_smoke_step = b.step("test-bindings", "Compile and run Zig/C/C++ binding smoke tests");
    // Each test binary that opens real sockets gets its own domain (see
    // addTestRun and test/support/domain.zig): the view smoke tests below,
    // then the runtime and DCPS tests.
    var dcps_test_domain: u32 = 1;
    const smoke_idl = b.path("test/bindings/smoke/binding_smoke.idl");
    // Filter benchmarks (docs/design/dynamic-data.md, section 6): the
    // generated getter against the type's TypeObjects, in each binding built.
    // Timings want -Doptimize=ReleaseFast; -Dbench-quick runs few iterations,
    // for the checks each benchmark makes, as CI does.
    const bench_filter_step = b.step("bench-filter", "Time filters through generated getters and through TypeObjects, per binding");
    const bench_quick = b.option(bool, "bench-quick", "bench-filter: few iterations, for its checks alone") orelse false;
    const bench_idl = b.path("bench/filter/bench_filter.idl");
    // The benchmarks run one at a time, so that none times another's load.
    var bench_last: ?*std.Build.Step = null;
    const view_smoke_idl = b.path("test/bindings/smoke/view_smoke.idl");

    const dds_adapter_mod = b.createModule(.{
        .root_source_file = b.path("test/bindings/smoke/zig_dds_adapter.zig"),
        .target = target,
        .optimize = optimize,
    });

    const gen_smoke_zig = b.addRunArtifact(zidl_exe);
    gen_smoke_zig.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
    gen_smoke_zig.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
    gen_smoke_zig.addArg("-o");
    const gen_smoke_zig_dir = gen_smoke_zig.addOutputDirectoryArg("zzdds-binding-smoke-zig");
    gen_smoke_zig.addFileArg(smoke_idl);

    const generated_smoke_mod = b.createModule(.{
        .root_source_file = gen_smoke_zig_dir.path(b, "binding_smoke_zzdds.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime.codec },
            .{ .name = "zidl_bindings", .module = runtime.bindings },
            .{ .name = "zzdds", .module = dds_adapter_mod },
        },
    });

    const zig_smoke_mod = b.createModule(.{
        .root_source_file = b.path("test/bindings/smoke/zig_smoke.zig"),
        .target = target,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime.codec },
            .{ .name = "zidl_bindings", .module = runtime.bindings },
            .{ .name = "zzdds", .module = dds_adapter_mod },
            .{ .name = "binding_smoke", .module = generated_smoke_mod },
        },
    });
    const zig_smoke = b.addExecutable(.{ .name = "zzdds_zig_binding_smoke", .root_module = zig_smoke_mod });
    binding_smoke_step.dependOn(&b.addRunArtifact(zig_smoke).step);

    if (need_c_abi) {
        // Generate dcps.h and dcps_cdr.c from dcps.idl.
        // (dcps_iface.c no longer generated; free function impls come from
        // --generate-c-api in Phase 3)
        const gen_dcps_c = b.addRunArtifact(zidl_exe);
        gen_dcps_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
        const gen_c_dir = gen_dcps_c.addOutputDirectoryArg("zzdds-c-binding");
        gen_c_dir_for_reuse = gen_c_dir;
        if (xtypes) gen_dcps_c.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
        gen_dcps_c.addFileArg(dcps_idl);

        gen_only_step.dependOn(&gen_dcps_c.step);

        const gen_zzdds_c = b.addRunArtifact(zidl_exe);
        gen_zzdds_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
        const gen_zzdds_c_dir = gen_zzdds_c.addOutputDirectoryArg("zzdds-c-ext-binding");
        gen_zzdds_c_dir_for_reuse = gen_zzdds_c_dir;
        gen_zzdds_c.addFileArg(b.path("idl/zzdds.idl"));
        gen_only_step.dependOn(&gen_zzdds_c.step);

        // Second, separate generation pass over the same two IDL files, this
        // time with --c-no-free: its .c output (dcps_cdr.c / zzdds_cdr.c)
        // is what actually gets compiled into zzdds_lib below, alongside
        // libzzdds's own native --zig-generate-c-api exports. The two can't
        // share one generation run: dcps.h/zzdds.h (installed above, for
        // every C/C++ consumer) must still *declare* _free -- it's a real,
        // available function, just implemented natively in Zig -- but the
        // .c file compiled in here must not *define* it a second time.
        // Confirmed by hitting this directly, not by inspection: compiling
        // the --c-no-free=false dcps_cdr.c into zzdds_lib produces 25
        // duplicate-symbol link errors, one per QoS/status/config struct
        // with a sequence field, all already exported via the native path.
        const gen_dcps_c_lib = b.addRunArtifact(zidl_exe);
        gen_dcps_c_lib.addArgs(&.{ "-b", "c", "--generate-interfaces", "--c-no-free", "-o" });
        const gen_c_lib_dir = gen_dcps_c_lib.addOutputDirectoryArg("zzdds-c-binding-lib");
        if (xtypes) gen_dcps_c_lib.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
        gen_dcps_c_lib.addFileArg(dcps_idl);
        gen_only_step.dependOn(&gen_dcps_c_lib.step);

        const gen_zzdds_c_lib = b.addRunArtifact(zidl_exe);
        gen_zzdds_c_lib.addArgs(&.{ "-b", "c", "--generate-interfaces", "--c-no-free", "-o" });
        const gen_zzdds_c_lib_dir = gen_zzdds_c_lib.addOutputDirectoryArg("zzdds-c-ext-binding-lib");
        gen_zzdds_c_lib.addFileArg(b.path("idl/zzdds.idl"));
        gen_only_step.dependOn(&gen_zzdds_c_lib.step);

        // The built-in types' C codec and typed API (builtin_types.h,
        // builtin_types_zzdds.h), compiled into libzzdds below.
        const gen_builtin_c_dir: ?std.Build.LazyPath = if (builtin_types) blk: {
            const gen = b.addRunArtifact(zidl_exe);
            gen.addArgs(&.{ "-b", "c", "--plugin", "zzdds", "--plugin-path" });
            gen.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
            gen.addArg("-o");
            const dir = gen.addOutputDirectoryArg("zzdds-builtin-types-c");
            gen.addFileArg(b.path("idl/builtin_types.idl"));
            gen_only_step.dependOn(&gen.step);
            for ([_][]const u8{ "builtin_types.h", "builtin_types_zzdds.h" }) |h| {
                b.getInstallStep().dependOn(&b.addInstallFileWithDir(dir.path(b, h), .header, h).step);
            }
            break :blk dir;
        } else null;

        // Install dcps.h → zig-out/include/
        const install_dcps_h = b.addInstallFileWithDir(
            gen_c_dir.path(b, "dcps.h"),
            .header,
            "dcps.h",
        );
        b.getInstallStep().dependOn(&install_dcps_h.step);

        const install_zzdds_h = b.addInstallFileWithDir(
            gen_zzdds_c_dir.path(b, "zzdds.h"),
            .header,
            "zzdds.h",
        );
        b.getInstallStep().dependOn(&install_zzdds_h.step);

        // Install zidl_cdr.h → zig-out/include/  (C users need it; dcps.h includes it)
        const install_zidl_cdr_h = b.addInstallFileWithDir(
            zidl_dep.path("packages/zidl-cdr/include/zidl_cdr.h"),
            .header,
            "zidl_cdr.h",
        );
        b.getInstallStep().dependOn(&install_zidl_cdr_h.step);

        // Install zidl_allocator.h → zig-out/include/  (C/C++ users need it; zzdds_c.h includes it)
        const install_zidl_allocator_h = b.addInstallFileWithDir(
            zidl_dep.path("packages/zidl-cdr/include/zidl_allocator.h"),
            .header,
            "zidl_allocator.h",
        );
        b.getInstallStep().dependOn(&install_zidl_allocator_h.step);

        // Install zidl_allocator_pmr.hpp → zig-out/include/  (C++ users need it;
        // generated _getOrCreate and zzdds_cpp.hpp both include it — cpp-binding only,
        // it's a C++ header)
        if (cpp_binding) {
            const install_zidl_allocator_pmr_hpp = b.addInstallFileWithDir(
                zidl_dep.path("packages/zidl-cdr/include/zidl_allocator_pmr.hpp"),
                .header,
                "zidl_allocator_pmr.hpp",
            );
            b.getInstallStep().dependOn(&install_zidl_allocator_pmr_hpp.step);
            // dcps.hpp includes it: `@external` members (the XTypes TypeObject IDL's).
            const install_zidl_external_hpp = b.addInstallFileWithDir(
                zidl_dep.path("packages/zidl-cdr/include/zidl_external.hpp"),
                .header,
                "zidl_external.hpp",
            );
            b.getInstallStep().dependOn(&install_zidl_external_hpp.step);
        }

        const install_zzdds_c_h = b.addInstallFileWithDir(
            b.path("include/zzdds_c.h"),
            .header,
            "zzdds_c.h",
        );
        b.getInstallStep().dependOn(&install_zzdds_c_h.step);

        // zidl_exe is now installed unconditionally near the top of this
        // function (see the comment there) — no longer gated on need_c_abi.

        // Share the codec archive across SDK exports and binding consumers.
        const zidl_cdr_lib = cdr_lib.?;

        // No zidl-cdr archive is installed. libzzdds contains zidl-cdr and
        // exports its whole C API, and C/C++ consumers link that one copy
        // (the CMake package's ZZDDS::zidl_cdr forwards to ZZDDS::zzdds), so a
        // process has one zidl-cdr and one zidl-cdr allocator.

        // libzzdds's root module is a second zzdds module (it has build
        // options of its own), so it gets generated modules of its own, whose
        // statics and constructors call it (see gen_dcps).
        const generated_dcps_mod_lib = b.createModule(.{
            .root_source_file = gen_output_dir.path(b, "dcps.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
            },
        });
        const generated_zzdds_mod_lib = b.createModule(.{
            .root_source_file = generated_zzdds_root,
            .target = target,
            .optimize = optimize,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
                .{ .name = "zzdds_generated", .module = generated_dcps_mod_lib },
            },
        });

        // Build libzzdds as a shared library exposing the C ABI surface.
        const zzdds_lib = b.addLibrary(.{
            .name = "zzdds",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = target,
                .optimize = optimize,
                .sanitize_thread = sanitize_thread,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtime.codec },
                    .{ .name = "zidl_bindings", .module = runtime.bindings },
                    .{ .name = "zzdds_generated", .module = generated_dcps_mod_lib },
                    .{ .name = "zzdds_ext_generated", .module = generated_zzdds_mod_lib },
                    .{ .name = "zzdds_disc_generated", .module = generated_rtps_disc_mod },
                    .{ .name = "zzdds_broker_generated", .module = generated_broker_mod },
                },
            }),
            // See zidl_cdr_lib's matching comment: -Dsanitize-thread=true
            // needs the LLVM backend forced to actually instrument anything.
            .use_llvm = if (sanitize_thread) true else null,
        });
        zzdds_lib.root_module.addOptions("build_options", build_options_lib);
        generated_dcps_mod_lib.addImport("zzdds_provider", zzdds_lib.root_module);
        if (builtin_types) addBuiltinTypes(b, gen_builtin_dir, zzdds_lib.root_module);
        generated_zzdds_mod_lib.addImport("zzdds_provider", zzdds_lib.root_module);
        zzdds_lib.root_module.link_libc = true;
        // Without this, only Zig's own `export fn` C-ABI surface
        // (--zig-generate-c-api) ends up in zzdds.dll's export table on
        // Windows -- the plain-struct CDR functions (dcps_cdr.c/
        // zzdds_cdr.c, compiled in as ordinary C source below, not Zig
        // `export fn`) have no dllexport annotation of their own and are
        // invisible to it, so any C/C++ consumer calling e.g.
        // DDS_TopicBuiltinTopicData_default() or
        // zzdds_DomainParticipantConfig_default() fails at Windows link
        // time with LNK2019 -- found building the Windows examples lane,
        // whose discovery/participant-config/shape examples call exactly
        // those. -fdll-export-fns is Windows-only -- Zig rejects it outright
        // ("only Windows OS targets support DLLs") on every other target.
        if (target.result.os.tag == .windows) {
            zzdds_lib.dll_export_fns = true;
        }
        if (target.result.os.tag == .windows) {
            zzdds_lib.root_module.linkSystemLibrary("ws2_32", .{});
            zzdds_lib.root_module.linkSystemLibrary("bcryptprimitives", .{});
            zzdds_lib.root_module.linkSystemLibrary("advapi32", .{});
        }

        // Compile in the plain-struct CDR functions (serialize/deserialize/
        // skip/default/key -- see the --c-no-free generation pass above for
        // why _free is excluded here even though it's fully declared in the
        // installed dcps.h/zzdds.h) that the C ABI header promises but,
        // until now, nothing ever linked: the entity/vtable half of the C
        // ABI (create_topic, create_datawriter, ...) has always come from
        // the native --zig-generate-c-api path below, which made it easy to
        // assume the plain-struct half worked the same way. It didn't --
        // DDS_DataWriterQos_default and friends were declared in dcps.h with
        // no body anywhere in libzzdds.so. Found via zzdds-examples'
        // hello_world C port; see docs/roadmap.md.
        zzdds_lib.root_module.addCSourceFile(.{
            .file = gen_c_lib_dir.path(b, "dcps_cdr.c"),
            .flags = &.{"-std=c99"},
        });
        zzdds_lib.root_module.addCSourceFile(.{
            .file = gen_zzdds_c_lib_dir.path(b, "zzdds_cdr.c"),
            .flags = &.{"-std=c99"},
        });
        zzdds_lib.root_module.addIncludePath(gen_c_lib_dir);
        zzdds_lib.root_module.addIncludePath(gen_zzdds_c_lib_dir);
        if (gen_builtin_c_dir) |dir| {
            for ([_][]const u8{ "builtin_types_cdr.c", "builtin_types_zzdds.c" }) |c| {
                zzdds_lib.root_module.addCSourceFile(.{ .file = dir.path(b, c), .flags = &.{"-std=c99"} });
            }
            // Its headers include dcps.h and zzdds.h as installed.
            zzdds_lib.root_module.addIncludePath(dir);
            zzdds_lib.root_module.addIncludePath(gen_c_dir);
            zzdds_lib.root_module.addIncludePath(gen_zzdds_c_dir);
        }
        zzdds_lib.root_module.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
        zzdds_lib.root_module.addIncludePath(b.path("include"));
        if (cdr_exports_in_library) {
            // See cdr_exports_in_library: the archive's own sources, compiled
            // as part of this shared library (src/root.zig imports the Zig half).
            zzdds_lib.root_module.addImport("zidl_cdr_exports", b.createModule(.{
                .root_source_file = zidl_dep.path("packages/zidl-cdr/src/shared_primitives.zig"),
                .target = target,
                .optimize = optimize,
                .sanitize_thread = sanitize_thread,
                .link_libc = true,
                .imports = &.{.{ .name = "zidl_cdr", .module = runtime.codec }},
            }));
            zzdds_lib.root_module.addCSourceFile(.{
                .file = zidl_dep.path("packages/zidl-cdr/src/zidl_cdr.c"),
                .flags = &.{"-std=c99"},
            });
        } else {
            linkCdr(zzdds_lib.root_module, zidl_cdr_lib);
        }

        // dll_export_fns (above) only covers Zig's own `export fn` surface,
        // not the plain C functions just compiled in from dcps_cdr.c/
        // zzdds_cdr.c -- confirmed empirically, not just by inspection: it
        // alone did NOT clear the Windows examples lane's LNK2019s. Those
        // two generated files need their own .def EXPORTS entries, built by
        // scanning them directly (tools/gen_windows_def.zig) rather than
        // hand-maintaining a symbol list that would silently drift out of
        // sync with the IDL. A .def file's EXPORTS section is additive
        // alongside whatever dll_export_fns already covers, never a
        // replacement, so this can't un-export anything that already works.
        if (target.result.os.tag == .windows) {
            const gen_windows_def_exe = b.addExecutable(.{
                .name = "gen_windows_def",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("tools/gen_windows_def.zig"),
                    .target = b.graph.host,
                    .optimize = .Debug,
                }),
            });
            const run_gen_def = b.addRunArtifact(gen_windows_def_exe);
            const zzdds_def = run_gen_def.addOutputFileArg("zzdds_generated.def");
            run_gen_def.addFileArg(gen_c_lib_dir.path(b, "dcps_cdr.c"));
            run_gen_def.addFileArg(gen_zzdds_c_lib_dir.path(b, "zzdds_cdr.c"));
            if (gen_builtin_c_dir) |dir| {
                run_gen_def.addFileArg(dir.path(b, "builtin_types_cdr.c"));
                run_gen_def.addFileArg(dir.path(b, "builtin_types_zzdds.c"));
            }
            // zidl-cdr's C API too, as libzzdds.so exports it elsewhere: a
            // consumer (the JNI glue, a C app) allocating what a generated
            // `_free` here frees must use this library's process-wide
            // allocator, not a copy of its own.
            // Both halves, C and Zig: C/C++ consumers get all of zidl-cdr
            // from here, as no archive is installed.
            run_gen_def.addFileArg(zidl_dep.path("packages/zidl-cdr/src/zidl_cdr.c"));
            run_gen_def.addFileArg(zidl_dep.path("packages/zidl-cdr/src/shared_primitives.zig"));
            zzdds_lib.win32_module_definition = zzdds_def;
            // Unlike addCSourceFile/addIncludePath, assigning
            // win32_module_definition directly does NOT wire up a step
            // dependency on its own -- confirmed the hard way: without
            // this, zzdds_lib's own compile step can run before
            // run_gen_def has produced the .def file, panicking
            // ("misconfigured build script": "getPath() was called on a
            // GeneratedFile that wasn't built yet") on the Windows
            // "Windows x86_64" core CI job, which is exactly where this
            // path first actually ran.
            zzdds_lib.step.dependOn(&run_gen_def.step);
        }

        const install_zzdds_lib_step: *std.Build.Step = if (target.result.os.tag == .macos) blk: {
            // Zig 0.16 incorrectly publishes the Mach-O linker-synthesized
            // ___dso_handle in a dylib's export trie. An Apple-clang C++
            // consumer with a destructible static then fails in ld-prime with
            // "target '___dso_handle' does not have address". Restrict the
            // installed dylib to its existing exports minus that private
            // runtime symbol. Keep the compile artifact unchanged for Zig's
            // own in-tree linking.
            const fix_exports = b.addSystemCommand(&.{"sh"});
            fix_exports.addFileArg(b.path("scripts/fix_macos_dylib_exports.sh"));
            fix_exports.addArtifactArg(zzdds_lib);
            const fixed_dylib = fix_exports.addOutputFileArg("libzzdds.dylib");
            break :blk &b.addInstallFileWithDir(fixed_dylib, .lib, "libzzdds.dylib").step;
        } else &b.addInstallArtifact(zzdds_lib, .{}).step;
        b.getInstallStep().dependOn(install_zzdds_lib_step);
        zzdds_lib_for_reuse = zzdds_lib;
        zzdds_lib_install_step = install_zzdds_lib_step;

        const gen_smoke_c = b.addRunArtifact(zidl_exe);
        gen_smoke_c.addArgs(&.{ "-b", "c", "--plugin", "zzdds", "--plugin-path" });
        gen_smoke_c.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
        gen_smoke_c.addArg("-o");
        const gen_smoke_c_dir = gen_smoke_c.addOutputDirectoryArg("zzdds-binding-smoke-c");
        gen_smoke_c.addFileArg(smoke_idl);

        const c_smoke_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        });
        c_smoke_mod.addCSourceFiles(.{
            .files = &.{"test/bindings/smoke/c_smoke.c"},
            .flags = &.{ "-std=c99", "-Wall" },
        });
        c_smoke_mod.addCSourceFile(.{
            .file = gen_smoke_c_dir.path(b, "binding_smoke_cdr.c"),
            .flags = &.{ "-std=c99", "-Wall" },
        });
        c_smoke_mod.addCSourceFile(.{
            .file = gen_smoke_c_dir.path(b, "binding_smoke_zzdds.c"),
            .flags = &.{ "-std=c99", "-Wall" },
        });
        // zidl-cdr comes from libzzdds, as for any C consumer.
        c_smoke_mod.sanitize_thread = sanitize_thread;
        c_smoke_mod.addIncludePath(gen_smoke_c_dir);
        c_smoke_mod.addIncludePath(gen_c_dir);
        c_smoke_mod.addIncludePath(gen_zzdds_c_dir);
        c_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
        c_smoke_mod.addIncludePath(b.path("include"));
        c_smoke_mod.linkLibrary(zzdds_lib);
        const c_smoke = b.addExecutable(.{ .name = "zzdds_c_binding_smoke", .root_module = c_smoke_mod });
        binding_smoke_step.dependOn(&addTestRun(b, c_smoke, &dcps_test_domain).step);

        // The filter benchmark compares the generated getter with the view.
        if (dynamic_types) {
            const gen_bench = b.addRunArtifact(zidl_exe);
            gen_bench.addArgs(&.{ "-b", "c", "--plugin", "zzdds", "--plugin-path" });
            gen_bench.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
            gen_bench.addArg("-o");
            const gen_bench_dir = gen_bench.addOutputDirectoryArg("zzdds-bench-filter-c");
            gen_bench.addFileArg(bench_idl);
            const bench_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
            bench_mod.addCSourceFiles(.{ .files = &.{"bench/filter/c_bench.c"}, .flags = &.{ "-std=c99", "-Wall" } });
            bench_mod.addCSourceFile(.{ .file = gen_bench_dir.path(b, "bench_filter_cdr.c"), .flags = &.{ "-std=c99", "-Wall" } });
            bench_mod.addCSourceFile(.{ .file = gen_bench_dir.path(b, "bench_filter_zzdds.c"), .flags = &.{ "-std=c99", "-Wall" } });
            bench_mod.addIncludePath(gen_bench_dir);
            bench_mod.addIncludePath(gen_c_dir);
            bench_mod.addIncludePath(gen_zzdds_c_dir);
            bench_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
            bench_mod.addIncludePath(b.path("include"));
            bench_mod.linkLibrary(zzdds_lib);
            const bench = b.addExecutable(.{ .name = "zzdds_c_bench_filter", .root_module = bench_mod });
            const run = addTestRun(b, bench, &dcps_test_domain);
            if (bench_quick) run.addArg("--quick");
            if (bench_last) |prev| run.step.dependOn(prev);
            bench_last = &run.step;
            bench_filter_step.dependOn(&run.step);
        }

        // The built-in types, as libzzdds ships them.
        if (gen_builtin_c_dir) |dir| {
            const m = b.createModule(.{ .target = target, .optimize = .Debug, .link_libc = true });
            m.addCSourceFiles(.{ .files = &.{"test/bindings/smoke/c_builtin_types.c"}, .flags = &.{ "-std=c99", "-Wall" } });
            m.sanitize_thread = sanitize_thread;
            for ([_]std.Build.LazyPath{ dir, gen_c_dir, gen_zzdds_c_dir, zidl_dep.path("packages/zidl-cdr/include"), b.path("include") }) |p| m.addIncludePath(p);
            m.linkLibrary(zzdds_lib);
            const exe = b.addExecutable(.{ .name = "zzdds_c_builtin_types", .root_module = m });
            binding_smoke_step.dependOn(&addTestRun(b, exe, &dcps_test_domain).step);
        }

        // Plain-C counterpart to cpp_allocator_smoke.cpp below: proves
        // zzdds_DomainParticipantFactory_create_with_allocator's C-ABI allocator injection
        // reaches every downstream allocation. No generated per-sample-type
        // CDR code needed (unlike c_smoke above) -- this only exercises
        // factory/participant lifecycle, not serialization.
        const c_alloc_smoke_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        });
        c_alloc_smoke_mod.addCSourceFiles(.{
            .files = &.{"test/bindings/smoke/c_allocator_smoke.c"},
            // C11 for <stdatomic.h>: the allocation counters are atomic.
            .flags = &.{ "-std=c11", "-Wall" },
        });
        c_alloc_smoke_mod.addIncludePath(gen_c_dir);
        c_alloc_smoke_mod.addIncludePath(gen_zzdds_c_dir);
        c_alloc_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
        c_alloc_smoke_mod.addIncludePath(b.path("include"));
        c_alloc_smoke_mod.linkLibrary(zzdds_lib);
        const c_alloc_smoke = b.addExecutable(.{ .name = "zzdds_c_allocator_smoke", .root_module = c_alloc_smoke_mod });
        binding_smoke_step.dependOn(&b.addRunArtifact(c_alloc_smoke).step);

        // An application's own manual runtime, selected by a factory and
        // driven from C.
        const c_runtime_smoke_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        });
        c_runtime_smoke_mod.addCSourceFiles(.{
            .files = &.{"test/bindings/smoke/c_runtime_smoke.c"},
            .flags = &.{ "-std=c99", "-Wall" },
        });
        c_runtime_smoke_mod.addIncludePath(gen_c_dir);
        c_runtime_smoke_mod.addIncludePath(gen_zzdds_c_dir);
        c_runtime_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
        c_runtime_smoke_mod.addIncludePath(b.path("include"));
        c_runtime_smoke_mod.linkLibrary(zzdds_lib);
        const c_runtime_smoke = b.addExecutable(.{ .name = "zzdds_c_runtime_smoke", .root_module = c_runtime_smoke_mod });
        binding_smoke_step.dependOn(&addTestRun(b, c_runtime_smoke, &dcps_test_domain).step);

        // The same, driven by an application's own poll() loop.
        const c_loop_smoke_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        });
        c_loop_smoke_mod.addCSourceFiles(.{
            .files = &.{"test/bindings/smoke/c_external_loop_smoke.c"},
            .flags = &.{ "-std=c99", "-Wall" },
        });
        c_loop_smoke_mod.addIncludePath(gen_c_dir);
        c_loop_smoke_mod.addIncludePath(gen_zzdds_c_dir);
        c_loop_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
        c_loop_smoke_mod.addIncludePath(b.path("include"));
        c_loop_smoke_mod.linkLibrary(zzdds_lib);
        if (target.result.os.tag == .windows) c_loop_smoke_mod.linkSystemLibrary("ws2_32", .{});
        const c_loop_smoke = b.addExecutable(.{ .name = "zzdds_c_external_loop_smoke", .root_module = c_loop_smoke_mod });
        binding_smoke_step.dependOn(&addTestRun(b, c_loop_smoke, &dcps_test_domain).step);

        // Read view types over a live reader: a sample written and taken with
        // the generated take_view in one participant, its view pointing into
        // the loan until return_view.
        const gen_view_c = b.addRunArtifact(zidl_exe);
        gen_view_c.addArgs(&.{ "-b", "c", "--plugin", "zzdds", "--plugin-path" });
        gen_view_c.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
        gen_view_c.addArgs(&.{ "--generate-views", "-o" });
        const gen_view_c_dir = gen_view_c.addOutputDirectoryArg("zzdds-view-smoke-c");
        gen_view_c.addFileArg(view_smoke_idl);
        const c_view_smoke_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        });
        c_view_smoke_mod.addCSourceFiles(.{
            .files = &.{"test/bindings/smoke/c_view_smoke.c"},
            .flags = &.{ "-std=c99", "-Wall" },
        });
        c_view_smoke_mod.addCSourceFile(.{
            .file = gen_view_c_dir.path(b, "view_smoke_cdr.c"),
            .flags = &.{ "-std=c99", "-Wall" },
        });
        c_view_smoke_mod.addCSourceFile(.{
            .file = gen_view_c_dir.path(b, "view_smoke_zzdds.c"),
            .flags = &.{ "-std=c99", "-Wall" },
        });
        c_view_smoke_mod.sanitize_thread = sanitize_thread;
        c_view_smoke_mod.addIncludePath(gen_view_c_dir);
        c_view_smoke_mod.addIncludePath(gen_c_dir);
        c_view_smoke_mod.addIncludePath(gen_zzdds_c_dir);
        c_view_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
        c_view_smoke_mod.addIncludePath(b.path("include"));
        c_view_smoke_mod.linkLibrary(zzdds_lib);
        const c_view_smoke = b.addExecutable(.{ .name = "zzdds_c_view_smoke", .root_module = c_view_smoke_mod });
        binding_smoke_step.dependOn(&addTestRun(b, c_view_smoke, &dcps_test_domain).step);

        if (cpp_binding) {
            const gen_smoke_cpp = b.addRunArtifact(zidl_exe);
            gen_smoke_cpp.addArgs(&.{ "-b", "cpp", "--plugin", "zzdds", "--plugin-path" });
            gen_smoke_cpp.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
            gen_smoke_cpp.addArgs(&.{"-o"});
            const gen_smoke_cpp_dir = gen_smoke_cpp.addOutputDirectoryArg("zzdds-binding-smoke-cpp");
            gen_smoke_cpp.addFileArg(smoke_idl);

            const cpp_smoke_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
                .link_libcpp = true,
            });
            cpp_smoke_mod.addCSourceFiles(.{
                .files = &.{"test/bindings/smoke/cpp_smoke.cpp"},
                .flags = &.{ "-std=c++17", "-Wall" },
            });
            cpp_smoke_mod.addCSourceFile(.{
                .file = gen_smoke_cpp_dir.path(b, "binding_smoke_cdr.cpp"),
                .flags = &.{ "-std=c++17", "-Wall" },
            });
            cpp_smoke_mod.addCSourceFile(.{
                .file = gen_smoke_cpp_dir.path(b, "binding_smoke_zzdds.cpp"),
                .flags = &.{ "-std=c++17", "-Wall" },
            });
            // zidl-cdr comes from libzzdds, as for any C++ consumer.
            cpp_smoke_mod.sanitize_thread = sanitize_thread;

            // Binding smoke test for zzdds_cpp.hpp's allocator-injection surfaces
            // (factory bootstrap + C++ wrapper-object PMR allocation), including
            // the PMR-exhaustion-must-not-leak-the-factory regression. Needs real
            // DCPS entities (DomainParticipantFactory/DomainParticipant), so it
            // generates its own --cpp-generate-impl output from the full dcps.idl
            // rather than reusing binding_smoke.idl's minimal CDR-only types.
            // dcps.hpp includes the plain-C "dcps.h", so this also needs its own
            // local -b c --generate-interfaces run -- reusing the outer gen_c_dir
            // (a separate zidl invocation) produces two independently-generated
            // copies of the same C-ABI declarations in one translation unit,
            // which clang rejects as conflicting redeclarations.
            const gen_alloc_smoke_c = b.addRunArtifact(zidl_exe);
            gen_alloc_smoke_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
            const gen_alloc_smoke_c_dir = gen_alloc_smoke_c.addOutputDirectoryArg("zzdds-binding-smoke-c-alloc");
            if (xtypes) gen_alloc_smoke_c.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
            gen_alloc_smoke_c.addFileArg(dcps_idl);

            const gen_alloc_smoke_zzdds_c = b.addRunArtifact(zidl_exe);
            gen_alloc_smoke_zzdds_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
            const gen_alloc_smoke_zzdds_c_dir = gen_alloc_smoke_zzdds_c.addOutputDirectoryArg("zzdds-binding-smoke-c-ext-alloc");
            gen_alloc_smoke_zzdds_c.addFileArg(b.path("idl/zzdds.idl"));

            const gen_alloc_smoke_cpp = b.addRunArtifact(zidl_exe);
            gen_alloc_smoke_cpp.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "-o" });
            const gen_alloc_smoke_cpp_dir = gen_alloc_smoke_cpp.addOutputDirectoryArg("zzdds-binding-smoke-cpp-alloc");
            if (xtypes) gen_alloc_smoke_cpp.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
            gen_alloc_smoke_cpp.addFileArg(dcps_idl);

            const gen_alloc_smoke_cpp_impl = b.addRunArtifact(zidl_exe);
            gen_alloc_smoke_cpp_impl.addArgs(&.{ "-b", "cpp", "--cpp-generate-impl" });
            gen_alloc_smoke_cpp_impl.addArgs(&cpp_impl_override_args);
            gen_alloc_smoke_cpp_impl.addArg("-o");
            const gen_alloc_smoke_cpp_impl_dir = gen_alloc_smoke_cpp_impl.addOutputDirectoryArg("zzdds-binding-smoke-cpp-alloc-impl");
            if (xtypes) gen_alloc_smoke_cpp_impl.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
            gen_alloc_smoke_cpp_impl.addFileArg(dcps_idl);

            const gen_alloc_smoke_zzdds_cpp = b.addRunArtifact(zidl_exe);
            gen_alloc_smoke_zzdds_cpp.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "-o" });
            const gen_alloc_smoke_zzdds_cpp_dir = gen_alloc_smoke_zzdds_cpp.addOutputDirectoryArg("zzdds-binding-smoke-cpp-ext-alloc");
            gen_alloc_smoke_zzdds_cpp.addFileArg(b.path("idl/zzdds.idl"));

            const gen_alloc_smoke_zzdds_cpp_impl = b.addRunArtifact(zidl_exe);
            gen_alloc_smoke_zzdds_cpp_impl.addArgs(&.{ "-b", "cpp", "--cpp-generate-impl" });
            gen_alloc_smoke_zzdds_cpp_impl.addArgs(&cpp_impl_override_args);
            gen_alloc_smoke_zzdds_cpp_impl.addArg("-o");
            const gen_alloc_smoke_zzdds_cpp_impl_dir = gen_alloc_smoke_zzdds_cpp_impl.addOutputDirectoryArg("zzdds-binding-smoke-cpp-ext-alloc-impl");
            gen_alloc_smoke_zzdds_cpp_impl.addFileArg(b.path("idl/zzdds.idl"));

            // --cpp-generate-impl redundantly regenerates its own copy of
            // dcps.hpp/zzdds.hpp alongside dcps_impl.hpp/zzdds_impl.hpp (a
            // second, independent zidl invocation on the same input, not
            // guaranteed byte-identical to --generate-interfaces's copy).
            // dcps_impl.hpp's own `#include "dcps.hpp"` is a quoted include,
            // which searches its own directory before any -I path, so simply
            // adding both generated dirs to the include path picks up TWO
            // different copies of the same declarations in one translation
            // unit. Fixed the way the real zig-build-install step already
            // avoids this for real consumers: copy only the needed files into
            // one merged directory, so every quoted #include resolves to a
            // single, deduplicated copy.
            const alloc_smoke_merged = b.addWriteFiles();
            _ = alloc_smoke_merged.addCopyFile(gen_alloc_smoke_cpp_dir.path(b, "dcps.hpp"), "dcps.hpp");
            _ = alloc_smoke_merged.addCopyFile(gen_alloc_smoke_c_dir.path(b, "dcps.h"), "dcps.h");
            _ = alloc_smoke_merged.addCopyFile(gen_alloc_smoke_cpp_impl_dir.path(b, "dcps_impl.hpp"), "dcps_impl.hpp");
            const alloc_smoke_dcps_impl_cpp = alloc_smoke_merged.addCopyFile(gen_alloc_smoke_cpp_impl_dir.path(b, "dcps_impl.cpp"), "dcps_impl.cpp");
            _ = alloc_smoke_merged.addCopyFile(gen_alloc_smoke_zzdds_cpp_dir.path(b, "zzdds.hpp"), "zzdds.hpp");
            _ = alloc_smoke_merged.addCopyFile(gen_alloc_smoke_zzdds_c_dir.path(b, "zzdds.h"), "zzdds.h");
            _ = alloc_smoke_merged.addCopyFile(gen_alloc_smoke_zzdds_cpp_impl_dir.path(b, "zzdds_impl.hpp"), "zzdds_impl.hpp");
            const alloc_smoke_zzdds_impl_cpp = alloc_smoke_merged.addCopyFile(gen_alloc_smoke_zzdds_cpp_impl_dir.path(b, "zzdds_impl.cpp"), "zzdds_impl.cpp");

            // The C++ binding smoke test's generated header includes "dcps.hpp"
            // (typed-reader condition methods take std::shared_ptr<DDS::ReadCondition>)
            // and its CDR source includes "dcps_impl.hpp" (and links against the
            // DataReaderImpl/DataWriterImpl definitions in dcps_impl.cpp), so it uses
            // the same merged, deduplicated directory: one copy each of
            // dcps.h/zzdds.h/dcps.hpp, for the reason given above.
            cpp_smoke_mod.addCSourceFile(.{
                .file = alloc_smoke_dcps_impl_cpp,
                .flags = &.{ "-std=c++17", "-Wall" },
            });
            cpp_smoke_mod.addCSourceFile(.{
                .file = alloc_smoke_zzdds_impl_cpp,
                .flags = &.{ "-std=c++17", "-Wall" },
            });
            cpp_smoke_mod.addIncludePath(gen_smoke_cpp_dir);
            cpp_smoke_mod.addIncludePath(alloc_smoke_merged.getDirectory());
            cpp_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
            cpp_smoke_mod.addIncludePath(b.path("include"));
            cpp_smoke_mod.linkLibrary(zzdds_lib);
            const cpp_smoke = b.addExecutable(.{ .name = "zzdds_cpp_binding_smoke", .root_module = cpp_smoke_mod });
            binding_smoke_step.dependOn(&addTestRun(b, cpp_smoke, &dcps_test_domain).step);

            // The filter benchmark compares the generated getter with the view.
            if (dynamic_types) {
                const gen_bench = b.addRunArtifact(zidl_exe);
                gen_bench.addArgs(&.{ "-b", "cpp", "--plugin", "zzdds", "--plugin-path" });
                gen_bench.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
                gen_bench.addArg("-o");
                const gen_bench_dir = gen_bench.addOutputDirectoryArg("zzdds-bench-filter-cpp");
                gen_bench.addFileArg(bench_idl);
                const bench_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true });
                const flags: []const []const u8 = &.{ "-std=c++17", "-Wall" };
                bench_mod.addCSourceFiles(.{ .files = &.{"bench/filter/cpp_bench.cpp"}, .flags = flags });
                bench_mod.addCSourceFile(.{ .file = gen_bench_dir.path(b, "bench_filter_cdr.cpp"), .flags = flags });
                bench_mod.addCSourceFile(.{ .file = gen_bench_dir.path(b, "bench_filter_zzdds.cpp"), .flags = flags });
                bench_mod.addCSourceFile(.{ .file = alloc_smoke_dcps_impl_cpp, .flags = flags });
                bench_mod.addCSourceFile(.{ .file = alloc_smoke_zzdds_impl_cpp, .flags = flags });
                bench_mod.addIncludePath(gen_bench_dir);
                bench_mod.addIncludePath(alloc_smoke_merged.getDirectory());
                bench_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
                bench_mod.addIncludePath(b.path("include"));
                bench_mod.linkLibrary(zzdds_lib);
                const bench = b.addExecutable(.{ .name = "zzdds_cpp_bench_filter", .root_module = bench_mod });
                const run = addTestRun(b, bench, &dcps_test_domain);
                if (bench_quick) run.addArg("--quick");
                if (bench_last) |prev| run.step.dependOn(prev);
                bench_last = &run.step;
                bench_filter_step.dependOn(&run.step);
            }

            // Read view types over a live reader, as c_view_smoke does: the
            // generated take_view into a ViewLoan. Built like the binding smoke
            // test above, from the same merged DCPS sources.
            const gen_view_cpp = b.addRunArtifact(zidl_exe);
            gen_view_cpp.addArgs(&.{ "-b", "cpp", "--plugin", "zzdds", "--plugin-path" });
            gen_view_cpp.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
            gen_view_cpp.addArgs(&.{ "--generate-views", "-o" });
            const gen_view_cpp_dir = gen_view_cpp.addOutputDirectoryArg("zzdds-view-smoke-cpp");
            gen_view_cpp.addFileArg(view_smoke_idl);
            const cpp_view_smoke_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
                .link_libcpp = true,
            });
            for ([_]std.Build.LazyPath{ b.path("test/bindings/smoke/cpp_view_smoke.cpp"), gen_view_cpp_dir.path(b, "view_smoke_cdr.cpp"), gen_view_cpp_dir.path(b, "view_smoke_zzdds.cpp"), alloc_smoke_dcps_impl_cpp, alloc_smoke_zzdds_impl_cpp }) |file| {
                cpp_view_smoke_mod.addCSourceFile(.{ .file = file, .flags = &.{ "-std=c++17", "-Wall" } });
            }
            cpp_view_smoke_mod.sanitize_thread = sanitize_thread;
            cpp_view_smoke_mod.addIncludePath(gen_view_cpp_dir);
            cpp_view_smoke_mod.addIncludePath(alloc_smoke_merged.getDirectory());
            cpp_view_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
            cpp_view_smoke_mod.addIncludePath(b.path("include"));
            cpp_view_smoke_mod.linkLibrary(zzdds_lib);
            const cpp_view_smoke = b.addExecutable(.{ .name = "zzdds_cpp_view_smoke", .root_module = cpp_view_smoke_mod });
            binding_smoke_step.dependOn(&addTestRun(b, cpp_view_smoke, &dcps_test_domain).step);

            // The built-in types, from the sources the C++ binding installs.
            if (gen_builtin_cpp_dir) |dir| {
                const m = b.createModule(.{ .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
                for ([_]std.Build.LazyPath{ b.path("test/bindings/smoke/cpp_builtin_types.cpp"), dir.path(b, "builtin_types_cdr.cpp"), dir.path(b, "builtin_types_zzdds.cpp"), alloc_smoke_dcps_impl_cpp, alloc_smoke_zzdds_impl_cpp }) |file| {
                    m.addCSourceFile(.{ .file = file, .flags = &.{ "-std=c++17", "-Wall" } });
                }
                m.sanitize_thread = sanitize_thread;
                for ([_]std.Build.LazyPath{ dir, alloc_smoke_merged.getDirectory(), zidl_dep.path("packages/zidl-cdr/include"), b.path("include") }) |inc| m.addIncludePath(inc);
                m.linkLibrary(zzdds_lib);
                const exe = b.addExecutable(.{ .name = "zzdds_cpp_builtin_types", .root_module = m });
                binding_smoke_step.dependOn(&addTestRun(b, exe, &dcps_test_domain).step);
            }

            // The tests below build the generated bindings and zzdds_cpp.hpp
            // twice: as usual, and with -fno-rtti -fno-exceptions, which they
            // must also compile and work under. A variant's runs follow the
            // previous variant's, since each test uses its own domain.
            const CppVariant = struct { suffix: []const u8, extra: []const []const u8 };
            const cpp_variants = [_]CppVariant{
                .{ .suffix = "", .extra = &.{} },
                .{ .suffix = "_no_rtti_no_exceptions", .extra = &.{ "-fno-rtti", "-fno-exceptions" } },
            };
            var prev_ext_run: ?*std.Build.Step = null;
            var prev_lifetime_run: ?*std.Build.Step = null;
            for (cpp_variants) |variant| {
                const test_flags = std.mem.concat(b.allocator, []const u8, &.{ &.{ "-std=c++17", "-Wall", "-Wextra" }, variant.extra }) catch @panic("OOM");
                const impl_flags = std.mem.concat(b.allocator, []const u8, &.{ &.{ "-std=c++17", "-Wall" }, variant.extra }) catch @panic("OOM");

                const cpp_alloc_smoke_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = .Debug,
                    .link_libc = true,
                    .link_libcpp = true,
                });
                cpp_alloc_smoke_mod.addCSourceFiles(.{
                    .files = &.{"test/bindings/smoke/cpp_allocator_smoke.cpp"},
                    .flags = test_flags,
                });
                cpp_alloc_smoke_mod.addCSourceFile(.{ .file = alloc_smoke_dcps_impl_cpp, .flags = impl_flags });
                cpp_alloc_smoke_mod.addCSourceFile(.{ .file = alloc_smoke_zzdds_impl_cpp, .flags = impl_flags });
                cpp_alloc_smoke_mod.addIncludePath(alloc_smoke_merged.getDirectory());
                cpp_alloc_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
                cpp_alloc_smoke_mod.addIncludePath(b.path("include"));
                cpp_alloc_smoke_mod.linkLibrary(zzdds_lib);
                const cpp_alloc_smoke = b.addExecutable(.{ .name = b.fmt("zzdds_cpp_allocator_smoke{s}", .{variant.suffix}), .root_module = cpp_alloc_smoke_mod });
                binding_smoke_step.dependOn(&b.addRunArtifact(cpp_alloc_smoke).step);

                // zzdds::Publisher::create_datawriter_ex / Subscriber::create_datareader_ex
                // through the zzdds_cpp.hpp wrappers, over real loopback discovery.
                const cpp_ext_smoke_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = .Debug,
                    .link_libc = true,
                    .link_libcpp = true,
                });
                cpp_ext_smoke_mod.addCSourceFiles(.{
                    .files = &.{"test/bindings/smoke/cpp_extension_smoke.cpp"},
                    .flags = test_flags,
                });
                cpp_ext_smoke_mod.addCSourceFile(.{ .file = alloc_smoke_dcps_impl_cpp, .flags = impl_flags });
                cpp_ext_smoke_mod.addCSourceFile(.{ .file = alloc_smoke_zzdds_impl_cpp, .flags = impl_flags });
                cpp_ext_smoke_mod.addIncludePath(alloc_smoke_merged.getDirectory());
                cpp_ext_smoke_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
                cpp_ext_smoke_mod.addIncludePath(b.path("include"));
                cpp_ext_smoke_mod.linkLibrary(zzdds_lib);
                const cpp_ext_smoke = b.addExecutable(.{ .name = b.fmt("zzdds_cpp_extension_smoke{s}", .{variant.suffix}), .root_module = cpp_ext_smoke_mod });
                const cpp_ext_smoke_run = b.addRunArtifact(cpp_ext_smoke);
                // Own domain: binding smoke binaries run in parallel with each other
                // (the Java smoke uses domain 0) and with `zig build test` lanes,
                // whose addTestRun domains count up from 1. Its ports (7400 +
                // 250*100 = 32400 up) stay below the OS ephemeral ranges (Linux
                // from 32768, Windows from 49152): a port in that range can be
                // taken by any socket on the machine first.
                cpp_ext_smoke_run.setEnvironmentVariable("ZZDDS_TEST_DOMAIN_BASE", "100");
                if (prev_ext_run) |prev| cpp_ext_smoke_run.step.dependOn(prev);
                prev_ext_run = &cpp_ext_smoke_run.step;
                binding_smoke_step.dependOn(&cpp_ext_smoke_run.step);

                // C++ listener registrations: one identity per object, and a listener
                // replaced mid-callback outlives that callback.
                const cpp_lifetime_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = .Debug,
                    .link_libc = true,
                    .link_libcpp = true,
                });
                cpp_lifetime_mod.addCSourceFiles(.{
                    .files = &.{"test/bindings/smoke/cpp_listener_registration.cpp"},
                    .flags = test_flags,
                });
                cpp_lifetime_mod.addCSourceFile(.{ .file = alloc_smoke_dcps_impl_cpp, .flags = impl_flags });
                cpp_lifetime_mod.addCSourceFile(.{ .file = alloc_smoke_zzdds_impl_cpp, .flags = impl_flags });
                cpp_lifetime_mod.addIncludePath(alloc_smoke_merged.getDirectory());
                cpp_lifetime_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
                cpp_lifetime_mod.addIncludePath(b.path("include"));
                cpp_lifetime_mod.linkLibrary(zzdds_lib);
                const cpp_lifetime = b.addExecutable(.{ .name = b.fmt("zzdds_cpp_listener_registration{s}", .{variant.suffix}), .root_module = cpp_lifetime_mod });
                const cpp_lifetime_run = b.addRunArtifact(cpp_lifetime);
                // Own domain, as above: 7400 + 250*101 = 32650, still below 32768.
                cpp_lifetime_run.setEnvironmentVariable("ZZDDS_TEST_DOMAIN_BASE", "101");
                if (prev_lifetime_run) |prev| cpp_lifetime_run.step.dependOn(prev);
                prev_lifetime_run = &cpp_lifetime_run.step;
                binding_smoke_step.dependOn(&cpp_lifetime_run.step);
            }
        }

        // Generate and install lib/pkgconfig/zzdds.pc.
        // prefix is derived at pkg-config time from ${pcfiledir} (the directory
        // holding this .pc file, i.e. <prefix>/lib/pkgconfig), so the install
        // tree stays relocatable — it can be renamed, moved, or extracted from
        // a release bundle without the header/library paths going stale. This
        // matches the CMake package config below, which does the same via
        // get_filename_component.
        const pc_content = b.fmt(
            \\prefix=${{pcfiledir}}/../..
            \\libdir=${{prefix}}/lib
            \\includedir=${{prefix}}/include
            \\
            \\Name: zzdds
            \\Description: Zenzen DDS — DDS implementation for Zig/C/C++
            \\Version: {s}
            \\Libs: -L${{libdir}} -lzzdds
            \\Cflags: -I${{includedir}}
            \\
        , .{package_version});
        const pc_wf = b.addWriteFiles();
        const pc_lp = pc_wf.add("zzdds.pc", pc_content);
        const install_pc = b.addInstallFileWithDir(pc_lp, .{ .custom = "lib/pkgconfig" }, "zzdds.pc");
        b.getInstallStep().dependOn(&install_pc.step);

        // Generate and install lib/cmake/ZZDDS/zzdds-config.cmake.
        // Uses get_filename_component to derive prefix relative to the config
        // file location, so the install tree is relocatable.
        const cmake_cfg_content = b.fmt(
            \\# Generated by the zzdds build system — do not edit.
            \\cmake_minimum_required(VERSION 3.14)
            \\
            \\get_filename_component(_ZZDDS_DIR "${{CMAKE_CURRENT_LIST_FILE}}" DIRECTORY)
            \\get_filename_component(_ZZDDS_PREFIX "${{_ZZDDS_DIR}}/../../.." ABSOLUTE)
            \\
            \\if(NOT TARGET ZZDDS::zzdds)
            \\    add_library(ZZDDS::zzdds SHARED IMPORTED)
            \\    if(WIN32)
            \\        # Windows keeps the runtime DLL and its link-time import
            \\        # library in separate install dirs (zig's own default:
            \\        # bin/zzdds.dll + lib/zzdds.lib) -- a SHARED IMPORTED
            \\        # target there needs BOTH IMPORTED_LOCATION (the DLL) and
            \\        # IMPORTED_IMPLIB (the .lib actually fed to the linker).
            \\        # Setting only IMPORTED_LOCATION (as the non-Windows
            \\        # branch below does, where the .so/.dylib IS both) leaves
            \\        # IMPORTED_IMPLIB unset, and CMake then has nothing to
            \\        # link consumers against -- surfaces downstream as
            \\        # "LINK : fatal error LNK1104: cannot open file
            \\        # 'ZZDDS::zzdds-NOTFOUND.obj'", not as a configure-time
            \\        # error here.
            \\        find_file(_ZZDDS_DLL
            \\            NAMES zzdds.dll
            \\            HINTS "${{_ZZDDS_PREFIX}}/bin"
            \\            NO_DEFAULT_PATH
            \\        )
            \\        find_library(_ZZDDS_IMPLIB
            \\            NAMES zzdds
            \\            HINTS "${{_ZZDDS_PREFIX}}/lib"
            \\            NO_DEFAULT_PATH
            \\        )
            \\        if(NOT _ZZDDS_DLL)
            \\            message(FATAL_ERROR "ZZDDS: zzdds.dll not found under ${{_ZZDDS_PREFIX}}/bin")
            \\        endif()
            \\        if(NOT _ZZDDS_IMPLIB)
            \\            message(FATAL_ERROR "ZZDDS: zzdds.lib not found under ${{_ZZDDS_PREFIX}}/lib")
            \\        endif()
            \\        set_target_properties(ZZDDS::zzdds PROPERTIES
            \\            IMPORTED_LOCATION "${{_ZZDDS_DLL}}"
            \\            IMPORTED_IMPLIB "${{_ZZDDS_IMPLIB}}"
            \\            INTERFACE_INCLUDE_DIRECTORIES "${{_ZZDDS_PREFIX}}/include"
            \\        )
            \\        unset(_ZZDDS_DLL CACHE)
            \\        unset(_ZZDDS_IMPLIB CACHE)
            \\    else()
            \\        find_library(_ZZDDS_SHLIB
            \\            NAMES zzdds
            \\            HINTS "${{_ZZDDS_PREFIX}}/lib"
            \\            NO_DEFAULT_PATH
            \\        )
            \\        if(NOT _ZZDDS_SHLIB)
            \\            message(FATAL_ERROR "ZZDDS: libzzdds not found under ${{_ZZDDS_PREFIX}}/lib")
            \\        endif()
            \\        set_target_properties(ZZDDS::zzdds PROPERTIES
            \\            IMPORTED_LOCATION "${{_ZZDDS_SHLIB}}"
            \\            INTERFACE_INCLUDE_DIRECTORIES "${{_ZZDDS_PREFIX}}/include"
            \\        )
            \\        unset(_ZZDDS_SHLIB CACHE)
            \\    endif()
            \\endif()
            \\
            \\# zidl-cdr's C API is part of libzzdds, which exports it: linking
            \\# that one copy keeps a second zidl-cdr, and a second allocator,
            \\# out of the program. ZZDDS::zidl_cdr stays for projects that name
            \\# it, and forwards to ZZDDS::zzdds.
            \\if(NOT TARGET ZZDDS::zidl_cdr)
            \\    add_library(ZZDDS::zidl_cdr INTERFACE IMPORTED)
            \\    set_target_properties(ZZDDS::zidl_cdr PROPERTIES
            \\        INTERFACE_LINK_LIBRARIES ZZDDS::zzdds
            \\    )
            \\endif()
            \\
            \\set(ZZDDS_ZIDL_EXECUTABLE "${{_ZZDDS_PREFIX}}/bin/{s}")
            \\set(ZZDDS_ZIDL_PLUGIN_EXECUTABLE "${{_ZZDDS_PREFIX}}/bin/{s}")
            \\set(ZZDDS_DCPS_IMPL_CPP   "${{_ZZDDS_PREFIX}}/src/dcps_impl.cpp")
            \\set(ZZDDS_ZZDDS_IMPL_CPP  "${{_ZZDDS_PREFIX}}/src/zzdds_impl.cpp")
            \\# The C++ built-in types' sources (DDS::KeyedStringDataWriter and the rest):
            \\# empty unless zzdds was built with them and the C++ binding.
            \\set(ZZDDS_BUILTIN_TYPES_CPP {s})
            \\set(ZZDDS_VERSION         "{s}")
            \\set(ZZDDS_FOUND           TRUE)
            \\
            \\unset(_ZZDDS_DIR)
            \\unset(_ZZDDS_PREFIX)
            \\
        , .{
            zidl_exe.out_filename,
            zidl_plugin_exe.out_filename,
            // Empty without them, so a consumer can always add the list.
            if (builtin_types and cpp_binding) "\"${_ZZDDS_PREFIX}/src/builtin_types_cdr.cpp\" \"${_ZZDDS_PREFIX}/src/builtin_types_zzdds.cpp\"" else "\"\"",
            package_version,
        });
        const cmake_wf = b.addWriteFiles();
        const cmake_lp = cmake_wf.add("zzdds-config.cmake", cmake_cfg_content);
        const install_cmake = b.addInstallFileWithDir(cmake_lp, .{ .custom = "lib/cmake/ZZDDS" }, "zzdds-config.cmake");
        b.getInstallStep().dependOn(&install_cmake.step);
    }

    // ── C++ language binding ──────────────────────────────────────────────────

    if (cpp_binding) {
        const gen_dcps_cpp = b.addRunArtifact(zidl_exe);
        gen_dcps_cpp.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "-o" });
        const gen_cpp_dir = gen_dcps_cpp.addOutputDirectoryArg("zzdds-cpp-binding");
        if (xtypes) gen_dcps_cpp.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
        gen_dcps_cpp.addFileArg(dcps_idl);

        gen_only_step.dependOn(&gen_dcps_cpp.step);

        const gen_zzdds_cpp = b.addRunArtifact(zidl_exe);
        gen_zzdds_cpp.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "-o" });
        const gen_zzdds_cpp_dir = gen_zzdds_cpp.addOutputDirectoryArg("zzdds-cpp-ext-binding");
        gen_zzdds_cpp.addFileArg(b.path("idl/zzdds.idl"));
        gen_only_step.dependOn(&gen_zzdds_cpp.step);

        const install_dcps_hpp = b.addInstallFileWithDir(
            gen_cpp_dir.path(b, "dcps.hpp"),
            .header,
            "dcps.hpp",
        );
        b.getInstallStep().dependOn(&install_dcps_hpp.step);

        const install_zzdds_hpp = b.addInstallFileWithDir(
            gen_zzdds_cpp_dir.path(b, "zzdds.hpp"),
            .header,
            "zzdds.hpp",
        );
        b.getInstallStep().dependOn(&install_zzdds_hpp.step);

        // Generate dcps_impl.hpp + dcps_impl.cpp (B1+B3 concrete Impl + listener bridges).
        //
        // --cpp-impl-override x4 + --cpp-impl-include: dcps.idl's own generation
        // pass has no visibility into zzdds.idl's separately-generated
        // zzdds::TopicImpl/DataWriterImpl/DataReaderImpl/DomainParticipantImpl --
        // without this, PublisherImpl::create_datawriter/DomainParticipantImpl::
        // create_topic/etc. always construct the base DDS::*Impl, and the
        // natural C++ idiom for reaching set_listener_ex/as_topic_description
        // (static_pointer_cast<zzdds::DataWriterImpl>(dw)) is undefined
        // behavior -- confirmed directly as a real segfault through a
        // corrupted vtable, not just by inspection. Found via zzdds-examples'
        // cpp/hello_world port; see docs/roadmap.md.
        //
        // The override targets aren't the raw generated zzdds::*Impl classes
        // (those are abstract -- entity interfaces don't get cross-module
        // operation flattening, so they only implement the *new* zzdds
        // methods, not the inherited DDS::* base ones) but the hand-written
        // *Support classes in zzdds_cpp.hpp that compose a full DDS::*Impl
        // and delegate every base method to it, same shape as the existing
        // DomainParticipantFactorySupport (which doesn't need this flag --
        // it's a bootstrap singleton, never constructed via another entity's
        // factory method).
        // See cpp_impl_override_args (file scope) for the override list.
        const gen_dcps_cpp_impl = b.addRunArtifact(zidl_exe);
        gen_dcps_cpp_impl.addArgs(&.{ "-b", "cpp", "--cpp-generate-impl" });
        gen_dcps_cpp_impl.addArgs(&cpp_impl_override_args);
        gen_dcps_cpp_impl.addArg("-o");
        const gen_cpp_impl_dir = gen_dcps_cpp_impl.addOutputDirectoryArg("zzdds-cpp-impl");
        if (xtypes) gen_dcps_cpp_impl.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
        gen_dcps_cpp_impl.addFileArg(dcps_idl);

        gen_only_step.dependOn(&gen_dcps_cpp_impl.step);

        const gen_zzdds_cpp_impl = b.addRunArtifact(zidl_exe);
        gen_zzdds_cpp_impl.addArgs(&.{ "-b", "cpp", "--cpp-generate-impl" });
        gen_zzdds_cpp_impl.addArgs(&cpp_impl_override_args);
        gen_zzdds_cpp_impl.addArg("-o");
        const gen_zzdds_cpp_impl_dir = gen_zzdds_cpp_impl.addOutputDirectoryArg("zzdds-cpp-ext-impl");
        gen_zzdds_cpp_impl.addFileArg(b.path("idl/zzdds.idl"));
        gen_only_step.dependOn(&gen_zzdds_cpp_impl.step);

        // Install dcps_impl.hpp → include/dcps_impl.hpp
        const install_dcps_impl_hpp = b.addInstallFileWithDir(
            gen_cpp_impl_dir.path(b, "dcps_impl.hpp"),
            .header,
            "dcps_impl.hpp",
        );
        b.getInstallStep().dependOn(&install_dcps_impl_hpp.step);

        const install_zzdds_impl_hpp = b.addInstallFileWithDir(
            gen_zzdds_cpp_impl_dir.path(b, "zzdds_impl.hpp"),
            .header,
            "zzdds_impl.hpp",
        );
        b.getInstallStep().dependOn(&install_zzdds_impl_hpp.step);

        const install_zzdds_cpp_hpp = b.addInstallFileWithDir(
            b.path("include/zzdds_cpp.hpp"),
            .header,
            "zzdds_cpp.hpp",
        );
        b.getInstallStep().dependOn(&install_zzdds_cpp_hpp.step);

        // Install dcps_impl.cpp → src/dcps_impl.cpp (source file for user compilation).
        // Users add this to their C++ build; it depends on dcps.hpp, dcps.h, zzdds_c.h.
        const install_dcps_impl_cpp = b.addInstallFileWithDir(
            gen_cpp_impl_dir.path(b, "dcps_impl.cpp"),
            .{ .custom = "src" },
            "dcps_impl.cpp",
        );
        b.getInstallStep().dependOn(&install_dcps_impl_cpp.step);

        const install_zzdds_impl_cpp = b.addInstallFileWithDir(
            gen_zzdds_cpp_impl_dir.path(b, "zzdds_impl.cpp"),
            .{ .custom = "src" },
            "zzdds_impl.cpp",
        );
        b.getInstallStep().dependOn(&install_zzdds_impl_cpp.step);

        if (gen_builtin_cpp_dir) |dir| {
            for ([_][]const u8{ "builtin_types.hpp", "builtin_types_zzdds.hpp" }) |h| {
                b.getInstallStep().dependOn(&b.addInstallFileWithDir(dir.path(b, h), .header, h).step);
            }
            for ([_][]const u8{ "builtin_types_cdr.cpp", "builtin_types_zzdds.cpp" }) |c| {
                b.getInstallStep().dependOn(&b.addInstallFileWithDir(dir.path(b, c), .{ .custom = "src" }, c).step);
            }
        }
    }

    // ── Java language binding ─────────────────────────────────────────────────

    if (java_binding) {
        const java_cdr = javaCdrRuntime(b, zidl_dep);

        // dcps.idl and zzdds.idl's Java ext-binding are generated with
        // different --java-package values (io.zzdds.dcps / io.zzdds.ext):
        // several ext-binding interfaces share a simple name with a
        // dcps.idl one (e.g. `DomainParticipantFactory`), so both would
        // clobber the same *Impl.java filename if installed into the same
        // flat directory — separate packages (and therefore separate
        // install subdirectories) avoid that collision entirely. Java
        // forbids a named package from referencing the unnamed one, which
        // is why dcps.idl gets a real package too, not just the extension.
        // --java-jni-cdr-allocator: what the JNI glue builds is released by
        // the generated C frees, which go through zidl-cdr's allocator
        // (--zig-generate-c-api-cdr-allocator above).
        const gen_dcps_java = b.addRunArtifact(zidl_exe);
        gen_dcps_java.addArgs(&.{ "-b", "java", "--generate-interfaces", "--java-jni-library", "zzdds_jni", "--java-package", "io.zzdds.dcps", "--handle-retire-hook", "zzdds_handle_retire", "--handle-retire-query", "zzdds_handle_retire_is_retired", "--listener-failure-report", "zzdds_listener_invocation_failed", "--java-jni-onload-hook", "zzdds_java_on_load", "--java-jni-cdr-allocator", "-o" });
        const gen_java_dir = gen_dcps_java.addOutputDirectoryArg("zzdds-java-binding");
        if (xtypes) gen_dcps_java.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
        gen_dcps_java.addFileArg(dcps_idl);

        gen_only_step.dependOn(&gen_dcps_java.step);

        // idl/zzdds.idl's Java "ext binding" (create_participant_ex,
        // DataWriterListenerEx, …) — needs zidl's cross-file Java type
        // support (--java-import-package tells it dcps.idl's own output
        // lives in a different package than this one) to correctly resolve
        // its `DDS::*` references instead of a bare (nonexistent) `DDS.Foo`.
        const gen_zzdds_ext_java = b.addRunArtifact(zidl_exe);
        gen_zzdds_ext_java.addArgs(&.{
            "-b",                               "java",
            "--generate-interfaces",            "--java-jni-library",
            "zzdds_jni",                        "--java-package",
            "io.zzdds.ext",                     "--java-import-package",
            "DDS=io.zzdds.dcps",                "--handle-retire-hook",
            "zzdds_handle_retire",              "--handle-retire-query",
            "zzdds_handle_retire_is_retired",   "--listener-failure-report",
            "zzdds_listener_invocation_failed", "-o",
        });
        const gen_zzdds_ext_java_dir = gen_zzdds_ext_java.addOutputDirectoryArg("zzdds-ext-java-binding");
        gen_zzdds_ext_java.addFileArg(b.path("idl/zzdds.idl"));

        gen_only_step.dependOn(&gen_zzdds_ext_java.step);

        // Built-in types (XTypes 1.3 §7.6.5) → io.zzdds.builtin, in zzdds.jar.
        var gen_builtin_java_dir: ?std.Build.LazyPath = null;
        if (builtin_types) {
            const gen_builtin_java = b.addRunArtifact(zidl_exe);
            gen_builtin_java.addArgs(&.{ "-b", "java", "--plugin", "zzdds", "--plugin-path" });
            gen_builtin_java.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
            gen_builtin_java.addArgs(&.{ "--java-package", "io.zzdds.builtin", "--java-import-package", "DDS=io.zzdds.dcps", "-o" });
            const dir = gen_builtin_java.addOutputDirectoryArg("zzdds-builtin-java");
            gen_builtin_java.addFileArg(b.path("idl/builtin_types.idl"));
            gen_only_step.dependOn(&gen_builtin_java.step);
            b.getInstallStep().dependOn(&b.addInstallDirectory(.{
                .source_dir = dir,
                .install_dir = .{ .custom = "java" },
                .install_subdir = "io/zzdds/builtin",
            }).step);
            gen_builtin_java_dir = dir;
        }

        // Install generated Java sources → zig-out/java/io/zzdds/{dcps,ext}/
        // — matching each file's own --java-package so a plain `javac`/`java`
        // run against zig-out/java (as the classpath root) resolves them.
        const install_java = b.addInstallDirectory(.{
            .source_dir = gen_java_dir,
            .install_dir = .{ .custom = "java" },
            .install_subdir = "io/zzdds/dcps",
        });
        b.getInstallStep().dependOn(&install_java.step);

        const install_zzdds_ext_java = b.addInstallDirectory(.{
            .source_dir = gen_zzdds_ext_java_dir,
            .install_dir = .{ .custom = "java" },
            .install_subdir = "io/zzdds/ext",
        });
        b.getInstallStep().dependOn(&install_zzdds_ext_java.step);

        // Install the hand-written io.zzdds.runtime.ZzddsRuntime.java — the
        // small fixed contract generated Java wrappers
        // call into (see java_runtime/ZzddsRuntime.java's javadoc).
        // Must land at the path matching its package for a plain `javac`
        // over zig-out/java/ to find it.
        const install_zzdds_runtime_java = b.addInstallFileWithDir(
            b.path("java_runtime/ZzddsRuntime.java"),
            .{ .custom = "java/io/zzdds/runtime" },
            "ZzddsRuntime.java",
        );
        b.getInstallStep().dependOn(&install_zzdds_runtime_java.step);

        // Compile the generated entity JNI bridge (dcps_jni.c) + the
        // hand-written ZzddsRuntime native implementation into one shared
        // library, linked against libzzdds. Needs a real JDK (for jni.h) —
        // skipped with a warning if one isn't found, same as zidl's own
        // Java JNI integration test.
        const maybe_java_for_jni = b.findProgram(.{ .names = &.{"java"} });
        const jni_include = if (maybe_java_for_jni) |java_path| findJniIncludeDir(b, java_path) else null;
        if (jni_include) |jni_inc| {
            const zzdds_jni_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            zzdds_jni_mod.addCSourceFile(.{
                .file = gen_java_dir.path(b, "dcps_jni.c"),
                .flags = &.{"-std=c99"},
            });
            zzdds_jni_mod.addCSourceFile(.{
                .file = gen_zzdds_ext_java_dir.path(b, "zzdds_jni.c"),
                .flags = &.{"-std=c99"},
            });
            zzdds_jni_mod.addCSourceFile(.{
                .file = b.path("java_runtime/zzdds_java_runtime.c"),
                .flags = &.{"-std=c11"},
            });
            zzdds_jni_mod.addIncludePath(gen_c_dir_for_reuse.?);
            zzdds_jni_mod.addIncludePath(gen_zzdds_c_dir_for_reuse.?);
            zzdds_jni_mod.addIncludePath(b.path("include"));
            zzdds_jni_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
            zzdds_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
            zzdds_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
            if (target.result.os.tag == .linux) {
                zzdds_jni_mod.addRPathSpecial("$ORIGIN");
            } else if (target.result.os.tag == .macos) {
                zzdds_jni_mod.addRPathSpecial("@loader_path");
            }
            if (target.result.os.tag == .windows) {
                zzdds_jni_mod.linkLibrary(zzdds_lib_for_reuse.?);
            } else {
                // Link libzzdds by file path so Zig does not bake .zig-cache/o/...
                // into libzzdds_jni's RUNPATH/LC_RPATH; both libraries install side
                // by side in lib/, so $ORIGIN / @loader_path resolves relocatably.
                zzdds_jni_mod.addObjectFile(zzdds_lib_for_reuse.?.getEmittedBin());
            }
            // The JNI glue allocates through zidl_cdr_alloc
            // (--java-jni-cdr-allocator), which libzzdds exports, so the glue
            // shares the library's process-wide allocator.
            const zzdds_jni_lib = b.addLibrary(.{
                .name = "zzdds_jni",
                .linkage = .dynamic,
                .root_module = zzdds_jni_mod,
            });
            const install_zzdds_jni_lib = b.addInstallArtifact(zzdds_jni_lib, .{});
            b.getInstallStep().dependOn(&install_zzdds_jni_lib.step);

            // Java binding smoke test + prebuilt share/java/zzdds.jar — see
            // JavaSmoke.java's own doc comment for why the smoke test runs end-to-end.
            if (b.findProgram(.{ .names = &.{"javac"} })) |javac| {
                var zzdds_jar_built: ?std.Build.LazyPath = null;
                if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |py_for_jar| {
                    const build_java_jar = b.addSystemCommand(&.{py_for_jar});
                    build_java_jar.addFileArg(b.path("scripts/build_java_sdk_jar.py"));
                    build_java_jar.addArgs(&.{ "--javac", javac });
                    build_java_jar.addArg("--dcps-dir");
                    build_java_jar.addDirectoryArg(gen_java_dir);
                    build_java_jar.addArg("--ext-dir");
                    build_java_jar.addDirectoryArg(gen_zzdds_ext_java_dir);
                    build_java_jar.addArg("--runtime-src");
                    build_java_jar.addFileArg(b.path("java_runtime/ZzddsRuntime.java"));
                    if (gen_builtin_java_dir) |dir| {
                        build_java_jar.addArg("--extra-dir");
                        build_java_jar.addDirectoryArg(dir);
                    }
                    if (java_cdr) |runtime_jar| {
                        build_java_jar.addArg("--zidl-cdr-jar");
                        build_java_jar.addFileArg(runtime_jar.jar);
                    }
                    build_java_jar.addArgs(&.{ "--version", package_version });
                    build_java_jar.addArg("--output");
                    const zzdds_jar = build_java_jar.addOutputFileArg("zzdds.jar");
                    const install_zzdds_jar = b.addInstallFileWithDir(
                        zzdds_jar,
                        .{ .custom = "share/java" },
                        "zzdds.jar",
                    );
                    b.getInstallStep().dependOn(&install_zzdds_jar.step);
                    zzdds_jar_built = zzdds_jar;
                }
                const gen_smoke_java = b.addRunArtifact(zidl_exe);
                gen_smoke_java.addArgs(&.{ "-b", "java", "--plugin", "zzdds", "--plugin-path" });
                gen_smoke_java.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
                gen_smoke_java.addArgs(&.{ "--java-import-package", "DDS=io.zzdds.dcps", "-o" });
                const gen_smoke_java_dir = gen_smoke_java.addOutputDirectoryArg("zzdds-java-binding-smoke");
                gen_smoke_java.addFileArg(smoke_idl);

                const compile_java_smoke = b.addSystemCommand(&.{ javac, "-d", "build-tmp/java-binding-smoke" });
                if (java_cdr) |runtime_jar| {
                    compile_java_smoke.addArg("-cp");
                    compile_java_smoke.addFileArg(runtime_jar.jar);
                }
                compile_java_smoke.addArgs(&.{"test/bindings/smoke/JavaSmoke.java"});
                for (&[_][]const u8{ "Binding_smoke.java", "BindingSmokeStatusTypeSupport.java", "BindingSmokeStatusDataWriter.java", "BindingSmokeStatusDataReader.java", "BindingSmokeBlobTypeSupport.java", "BindingSmokeBlobDataWriter.java", "BindingSmokeBlobDataReader.java", "BindingSmokeBigKeyTypeSupport.java", "BindingSmokeBigKeyDataWriter.java", "BindingSmokeBigKeyDataReader.java", "BindingSmokeMutableTypeSupport.java", "BindingSmokeMutableDataWriter.java", "BindingSmokeMutableDataReader.java", "BindingSmokeMutableKeylessTypeSupport.java", "BindingSmokeMutableKeylessDataWriter.java", "BindingSmokeMutableKeylessDataReader.java", "BindingSmokeNestedTypeSupport.java", "BindingSmokeNestedDataWriter.java", "BindingSmokeNestedDataReader.java" }) |f| {
                    compile_java_smoke.addFileArg(gen_smoke_java_dir.path(b, f));
                }
                for (&[_][]const u8{
                    "Dcps.java",                     "ConditionImpl.java",
                    "ContentFilteredTopicImpl.java", "DataReaderImpl.java",
                    "DataReaderListenerImpl.java",   "DataWriterImpl.java",
                    "DataWriterListenerImpl.java",   "DomainParticipantFactoryImpl.java",
                    "DomainParticipantImpl.java",    "DomainParticipantListenerImpl.java",
                    "EntityImpl.java",               "GuardConditionImpl.java",
                    "ListenerImpl.java",             "MultiTopicImpl.java",
                    "PublisherImpl.java",            "PublisherListenerImpl.java",
                    "QueryConditionImpl.java",       "ReadConditionImpl.java",
                    "StatusConditionImpl.java",      "SubscriberImpl.java",
                    "SubscriberListenerImpl.java",   "TopicDescriptionImpl.java",
                    "TopicImpl.java",                "TopicListenerImpl.java",
                    "TypeSupportImpl.java",          "WaitSetImpl.java",
                }) |f| {
                    compile_java_smoke.addFileArg(gen_java_dir.path(b, f));
                }
                // idl/zzdds.idl's ext binding (DataWriterListenerEx /
                // on_reliable_reader_ready, …) — see JavaSmoke.java's use of
                // ZzddsRuntime.asZzddsPublisher/asZzddsSubscriber and
                // create_datawriter_ex/create_datareader_ex. The runtime boxes
                // the ext *Impl classes by name (JNI FindClass), so every one it
                // can return must be compiled here even if JavaSmoke.java never
                // names it.
                for (&[_][]const u8{
                    "Zzdds.java",
                    "DataReaderImpl.java",
                    "DataReaderListenerExImpl.java",
                    "DataWriterImpl.java",
                    "DataWriterListenerExImpl.java",
                    "ContentFilteredTopicImpl.java",
                    "DomainParticipantFactoryImpl.java",
                    "ExecutionRuntimeImpl.java",
                    "DomainParticipantImpl.java",
                    "PublisherImpl.java",
                    "SubscriberImpl.java",
                    "TopicImpl.java",
                }) |f| {
                    compile_java_smoke.addFileArg(gen_zzdds_ext_java_dir.path(b, f));
                }
                compile_java_smoke.addFileArg(b.path("java_runtime/ZzddsRuntime.java"));

                // Both libzzdds and libzzdds_jni need to live in the SAME
                // directory the JVM loads from -- not just libzzdds_jni's
                // own build-cache emit dir (which is all -Djava.library.path
                // pointed at before). On Linux/macOS this was moot: Zig
                // auto-adds an rpath from libzzdds_jni to libzzdds's build
                // output when one links the other in the same graph, so the
                // dependency resolved regardless of directory layout. PE/COFF
                // (Windows) has no rpath equivalent -- confirmed the hard way
                // (PR #65 CI): the JVM loaded zzdds_jni.dll fine via
                // java.library.path, but then failed with
                // "UnsatisfiedLinkError: ... Can't find dependent libraries"
                // because zzdds.dll (its dependency) wasn't anywhere Windows'
                // DLL search order looks. Using the real install directory
                // (both libraries install to the same dest_dir -- `bin` on
                // Windows since .dll counts as isDll(), `lib` elsewhere, see
                // InstallArtifact's own default dest_dir logic) and adding it
                // to PATH in the launcher fixes this on Windows and is a
                // harmless no-op on Linux/macOS (their loader never
                // consults PATH for this).

                // Resolve installed paths during make, then set PATH in the launcher.
                // The JVM also needs PATH for transitive DLL loads on Windows.
                const launcher = b.addExecutable(.{
                    .name = "run-with-library-path",
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("tools/run_with_library_path.zig"),
                        .target = b.graph.host,
                        .optimize = .ReleaseSafe,
                    }),
                });
                const library_dir: std.Build.LazyPath = .{ .relative = .{
                    .base = if (target.result.os.tag == .windows) .install_bin else .install_lib,
                } };
                const run_java_smoke = b.addRunArtifact(launcher);
                run_java_smoke.addDirectoryArg2(library_dir, .{ .make_absolute = true });
                run_java_smoke.addArgs(&.{ maybe_java_for_jni.?, "--enable-native-access=ALL-UNNAMED", "-Xss8m", "-cp", "build-tmp/java-binding-smoke" });
                if (java_cdr) |runtime_jar| {
                    run_java_smoke.addArg("--zidl-cdr-runtime");
                    run_java_smoke.addFileArg(runtime_jar.jar);
                }
                run_java_smoke.addDirectoryArg2(library_dir, .{ .prefix = "-Djava.library.path=", .make_absolute = true });
                run_java_smoke.addArg("JavaSmoke");
                run_java_smoke.step.dependOn(&compile_java_smoke.step);
                run_java_smoke.step.dependOn(&install_zzdds_jni_lib.step);
                run_java_smoke.step.dependOn(zzdds_lib_install_step.?);
                binding_smoke_step.dependOn(&run_java_smoke.step);

                // The built-in types, from zzdds.jar as users get them.
                if (gen_builtin_java_dir != null) if (zzdds_jar_built) |zzdds_jar| {
                    const compile_java_builtin = b.addSystemCommand(&.{ javac, "-d", "build-tmp/java-builtin-types", "-cp" });
                    compile_java_builtin.addFileArg(zzdds_jar);
                    compile_java_builtin.addFileArg(b.path("test/bindings/smoke/JavaBuiltinTypes.java"));
                    const run_java_builtin = b.addRunArtifact(launcher);
                    run_java_builtin.addDirectoryArg2(library_dir, .{ .make_absolute = true });
                    run_java_builtin.addArgs(&.{ maybe_java_for_jni.?, "--enable-native-access=ALL-UNNAMED", "-Xss8m", "-cp", "build-tmp/java-builtin-types", "--zidl-cdr-runtime" });
                    run_java_builtin.addFileArg(zzdds_jar);
                    if (java_cdr) |runtime_jar| {
                        run_java_builtin.addArg("--zidl-cdr-runtime");
                        run_java_builtin.addFileArg(runtime_jar.jar);
                    }
                    run_java_builtin.addDirectoryArg2(library_dir, .{ .prefix = "-Djava.library.path=", .make_absolute = true });
                    run_java_builtin.addArg("JavaBuiltinTypes");
                    run_java_builtin.step.dependOn(&compile_java_builtin.step);
                    run_java_builtin.step.dependOn(&install_zzdds_jni_lib.step);
                    run_java_builtin.step.dependOn(zzdds_lib_install_step.?);
                    binding_smoke_step.dependOn(&run_java_builtin.step);
                };

                // The filter benchmark, from zzdds.jar as users get it.
                if (dynamic_types) if (zzdds_jar_built) |zzdds_jar| {
                    const gen_bench_java = b.addRunArtifact(zidl_exe);
                    gen_bench_java.addArgs(&.{ "-b", "java", "--plugin", "zzdds", "--plugin-path" });
                    gen_bench_java.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
                    gen_bench_java.addArgs(&.{ "--java-import-package", "DDS=io.zzdds.dcps", "-o" });
                    const gen_bench_java_dir = gen_bench_java.addOutputDirectoryArg("zzdds-bench-filter-java");
                    gen_bench_java.addFileArg(bench_idl);
                    // The launcher joins the runtime jar onto -cp.
                    const compile_bench = b.addRunArtifact(launcher);
                    compile_bench.addDirectoryArg2(library_dir, .{ .make_absolute = true });
                    compile_bench.addArgs(&.{ javac, "-d", "build-tmp/java-bench-filter", "-cp" });
                    compile_bench.addFileArg(zzdds_jar);
                    if (java_cdr) |runtime_jar| {
                        compile_bench.addArg("--zidl-cdr-runtime");
                        compile_bench.addFileArg(runtime_jar.jar);
                    }
                    compile_bench.addFileArg(b.path("bench/filter/JavaBench.java"));
                    for (&[_][]const u8{ "Bench_filter.java", "BenchFilter_SmallTypeSupport.java", "BenchFilter_LargeTypeSupport.java" }) |f| {
                        compile_bench.addFileArg(gen_bench_java_dir.path(b, f));
                    }
                    const run = b.addRunArtifact(launcher);
                    run.addDirectoryArg2(library_dir, .{ .make_absolute = true });
                    run.addArgs(&.{ maybe_java_for_jni.?, "--enable-native-access=ALL-UNNAMED", "-Xss8m", "-cp", "build-tmp/java-bench-filter", "--zidl-cdr-runtime" });
                    run.addFileArg(zzdds_jar);
                    if (java_cdr) |runtime_jar| {
                        run.addArg("--zidl-cdr-runtime");
                        run.addFileArg(runtime_jar.jar);
                    }
                    run.addDirectoryArg2(library_dir, .{ .prefix = "-Djava.library.path=", .make_absolute = true });
                    run.addArg("JavaBench");
                    if (bench_quick) run.addArg("--quick");
                    run.setEnvironmentVariable("ZZDDS_TEST_DOMAIN_BASE", b.fmt("{d}", .{dcps_test_domain}));
                    dcps_test_domain += 1;
                    run.step.dependOn(&compile_bench.step);
                    run.step.dependOn(&install_zzdds_jni_lib.step);
                    run.step.dependOn(zzdds_lib_install_step.?);
                    if (bench_last) |prev| run.step.dependOn(prev);
                    bench_last = &run.step;
                    bench_filter_step.dependOn(&run.step);
                };
            } else {
                std.log.warn("javac not found — skipping Java binding smoke test", .{});
            }
        } else {
            std.log.warn("jni.h not found under the detected JAVA_HOME — skipping libzzdds_jni.so (Java entity/runtime JNI bridge)", .{});
        }
    }

    // ── Python language binding ───────────────────────────────────────────────

    if (python_binding) {
        const gen_dcps_py = b.addRunArtifact(zidl_exe);
        gen_dcps_py.addArgs(&.{
            "-b",                           "python",
            "--no-typesupport",             "--generate-interfaces",
            "--python-c-module",            "zzdds._zzdds_py",
            "--handle-retire-hook",         "zzdds_handle_retire",
            "--handle-retire-query",        "zzdds_handle_retire_is_retired",
            "--listener-failure-report",    "zzdds_listener_invocation_failed",
            "--python-init-hook",           "zzdds_python_runtime_init",
            "--python-c-api-cdr-allocator", "-o",
        });
        const gen_py_dir = gen_dcps_py.addOutputDirectoryArg("zzdds-python-binding");
        if (xtypes) gen_dcps_py.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
        gen_dcps_py.addFileArg(dcps_idl);
        gen_only_step.dependOn(&gen_dcps_py.step);

        const gen_zzdds_ext_py = b.addRunArtifact(zidl_exe);
        gen_zzdds_ext_py.addArgs(&.{
            "-b",                           "python",
            "--no-typesupport",             "--generate-interfaces",
            "--python-c-module",            "zzdds._zzdds_py",
            "--python-import-package",      "DDS=zzdds.dcps",
            "--handle-retire-hook",         "zzdds_handle_retire",
            "--handle-retire-query",        "zzdds_handle_retire_is_retired",
            "--listener-failure-report",    "zzdds_listener_invocation_failed",
            "--python-c-api-cdr-allocator", "-I",
        });
        gen_zzdds_ext_py.addDirectoryArg(b.path("idl"));
        gen_zzdds_ext_py.addArg("-o");
        const gen_zzdds_ext_py_dir = gen_zzdds_ext_py.addOutputDirectoryArg("zzdds-ext-python-binding");
        gen_zzdds_ext_py.addFileArg(b.path("idl/zzdds.idl"));
        gen_only_step.dependOn(&gen_zzdds_ext_py.step);

        // Install pure-Python package sources → zig-out/python/zzdds/ and zig-out/python/zidl_cdr/
        const install_dcps_py = b.addInstallFileWithDir(gen_py_dir.path(b, "dcps.py"), .{ .custom = "python/zzdds" }, "dcps.py");
        const install_ext_py = b.addInstallFileWithDir(gen_zzdds_ext_py_dir.path(b, "zzdds.py"), .{ .custom = "python/zzdds" }, "zzdds.py");
        const install_init_py = b.addInstallFileWithDir(b.path("python_runtime/__init__.py"), .{ .custom = "python/zzdds" }, "__init__.py");
        const install_rt_py = b.addInstallFileWithDir(b.path("python_runtime/runtime.py"), .{ .custom = "python/zzdds" }, "runtime.py");
        const install_py_typed = b.addInstallFileWithDir(b.path("python_runtime/py.typed"), .{ .custom = "python/zzdds" }, "py.typed");
        const install_pyi = b.addInstallFileWithDir(b.path("python_runtime/_zzdds_py.pyi"), .{ .custom = "python/zzdds" }, "_zzdds_py.pyi");
        const install_zidl_cli = b.addInstallFileWithDir(b.path("python_runtime/_zidl_cli.py"), .{ .custom = "python/zzdds" }, "_zidl_cli.py");
        const install_zidl_cdr_py = b.addInstallDirectory(.{
            .source_dir = zidl_dep.path("packages/zidl-cdr-python/src/zidl_cdr"),
            .install_dir = .{ .custom = "python" },
            .install_subdir = "zidl_cdr",
        });
        b.getInstallStep().dependOn(&install_dcps_py.step);
        b.getInstallStep().dependOn(&install_ext_py.step);
        b.getInstallStep().dependOn(&install_init_py.step);
        b.getInstallStep().dependOn(&install_rt_py.step);
        b.getInstallStep().dependOn(&install_py_typed.step);
        b.getInstallStep().dependOn(&install_pyi.step);
        b.getInstallStep().dependOn(&install_zidl_cli.step);
        b.getInstallStep().dependOn(&install_zidl_cdr_py.step);

        // Built-in types (XTypes 1.3 §7.6.5): zzdds.builtin_types and its
        // typed wrappers, zzdds.builtin_types_zzdds.
        var install_builtin_py: ?*std.Build.Step = null;
        if (builtin_types) {
            const gen_builtin_py = b.addRunArtifact(zidl_exe);
            gen_builtin_py.addArgs(&.{ "-b", "python", "--plugin", "zzdds", "--plugin-path" });
            gen_builtin_py.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
            gen_builtin_py.addArg("-o");
            const gen_builtin_py_dir = gen_builtin_py.addOutputDirectoryArg("zzdds-builtin-python");
            gen_builtin_py.addFileArg(b.path("idl/builtin_types.idl"));
            gen_only_step.dependOn(&gen_builtin_py.step);
            const step = b.step("install-python-builtin-types", "Install the Python built-in types modules");
            for ([_][]const u8{ "builtin_types.py", "builtin_types_zzdds.py" }) |f| {
                const install = b.addInstallFileWithDir(gen_builtin_py_dir.path(b, f), .{ .custom = "python/zzdds" }, f);
                b.getInstallStep().dependOn(&install.step);
                step.dependOn(&install.step);
            }
            install_builtin_py = step;
        }

        const maybe_python = b.findProgram(.{ .names = &.{ "python3", "python" } });
        const py_include = if (maybe_python) |py_path| findPythonIncludeDir(b, py_path) else null;
        const py_win_lib: ?[]const u8 = if (target.result.os.tag == .windows and maybe_python != null)
            findPythonWindowsLib(b, maybe_python.?)
        else
            null;
        if (py_include) |py_inc| {
            if (target.result.os.tag == .windows and py_win_lib == null) {
                std.log.warn("python3.lib not found — skipping _zzdds_py abi3 C extension", .{});
            } else {
                const ext_suffix = if (target.result.os.tag == .windows) ".pyd" else ".abi3.so";
                const zzdds_py_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                });
                zzdds_py_mod.addCSourceFile(.{
                    .file = gen_py_dir.path(b, "dcps_py.c"),
                    .flags = &.{ "-Wall", "-Wextra", "-Werror", "-DZIDL_PY_EXPORT_RUNTIME" },
                });
                zzdds_py_mod.addCSourceFile(.{
                    .file = gen_zzdds_ext_py_dir.path(b, "zzdds_py.c"),
                    .flags = &.{ "-Wall", "-Wextra", "-Werror", "-DZIDL_PY_IMPORT_RUNTIME" },
                });
                zzdds_py_mod.addCSourceFile(.{
                    .file = b.path("python_runtime/zzdds_python_runtime.c"),
                    .flags = &.{ "-Wall", "-Wextra", "-Werror" },
                });
                zzdds_py_mod.addIncludePath(gen_c_dir_for_reuse.?);
                zzdds_py_mod.addIncludePath(gen_zzdds_c_dir_for_reuse.?);
                zzdds_py_mod.addIncludePath(b.path("include"));
                zzdds_py_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
                zzdds_py_mod.addIncludePath(.{ .cwd_relative = py_inc });
                if (target.result.os.tag == .linux) {
                    if (findPythonMultiarchPyconfig(b, maybe_python.?)) |ma_cfg| {
                        const ma_wf = b.addWriteFiles();
                        _ = ma_wf.addCopyFile(.{ .cwd_relative = ma_cfg.abs_path }, ma_cfg.rel_path);
                        zzdds_py_mod.addIncludePath(ma_wf.getDirectory());
                    }
                }
                if (target.result.os.tag == .linux) {
                    zzdds_py_mod.addRPathSpecial("$ORIGIN");
                    zzdds_py_mod.addRPathSpecial("$ORIGIN/../../lib");
                } else if (target.result.os.tag == .macos) {
                    zzdds_py_mod.addRPathSpecial("@loader_path");
                    zzdds_py_mod.addRPathSpecial("@loader_path/../../lib");
                }
                if (target.result.os.tag == .windows) {
                    zzdds_py_mod.linkLibrary(zzdds_lib_for_reuse.?);
                } else {
                    // Link libzzdds by file path so Zig does not inject a build-cache
                    // .zig-cache/o/... entry into RUNPATH/LC_RPATH ahead of $ORIGIN.
                    zzdds_py_mod.addObjectFile(zzdds_lib_for_reuse.?.getEmittedBin());
                }
                if (py_win_lib) |win_lib| {
                    zzdds_py_mod.addObjectFile(.{ .cwd_relative = win_lib });
                }
                const zzdds_py_lib = b.addLibrary(.{
                    .name = "_zzdds_py",
                    .linkage = .dynamic,
                    .root_module = zzdds_py_mod,
                });
                zzdds_py_lib.linker_allow_shlib_undefined = true;

                const install_zzdds_py_ext = b.addInstallFileWithDir(
                    zzdds_py_lib.getEmittedBin(),
                    .{ .custom = "python/zzdds" },
                    b.fmt("_zzdds_py{s}", .{ext_suffix}),
                );
                b.getInstallStep().dependOn(&install_zzdds_py_ext.step);

                // End-to-end Python binding smoke test (real UDP discovery, listeners, WaitSet, CFT, loans).
                // Runs against the actual installed zig-out/python/ tree so RPATH
                // ($ORIGIN/../../lib on Linux, @loader_path/../../lib on macOS,
                // ../../bin/zzdds.dll on Windows) is exercised directly.
                const gen_smoke_py = b.addRunArtifact(zidl_exe);
                gen_smoke_py.addArgs(&.{ "-b", "python", "--plugin", "zzdds", "--plugin-path" });
                gen_smoke_py.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
                gen_smoke_py.addArg("-o");
                const gen_smoke_py_dir = gen_smoke_py.addOutputDirectoryArg("zzdds-python-binding-smoke");
                gen_smoke_py.addFileArg(smoke_idl);

                const py_launcher = b.addExecutable(.{
                    .name = "run-with-library-path-py",
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("tools/run_with_library_path.zig"),
                        .target = b.graph.host,
                        .optimize = .ReleaseSafe,
                    }),
                });
                const py_lib_dir: std.Build.LazyPath = .{ .relative = .{
                    .base = if (target.result.os.tag == .windows) .install_bin else .install_lib,
                } };
                const py_install_dir: std.Build.LazyPath = .{ .relative = .{
                    .base = .install_prefix,
                    .sub_path = "python",
                } };
                const run_py_smoke = b.addRunArtifact(py_launcher);
                run_py_smoke.addDirectoryArg2(py_lib_dir, .{ .make_absolute = true });
                run_py_smoke.addArgs(&.{
                    maybe_python.?,
                    "-B",
                    "-c",
                    "import sys; sys.path.insert(0, sys.argv[1]); sys.path.insert(0, sys.argv[2]); exec(open(sys.argv[3], encoding='utf-8').read(), {'__name__': '__main__'})",
                });
                run_py_smoke.addDirectoryArg2(py_install_dir, .{ .make_absolute = true });
                run_py_smoke.addDirectoryArg(gen_smoke_py_dir);
                run_py_smoke.addFileArg(b.path("test/bindings/smoke/python_smoke.py"));
                run_py_smoke.step.dependOn(zzdds_lib_install_step.?);
                run_py_smoke.step.dependOn(&install_dcps_py.step);
                run_py_smoke.step.dependOn(&install_ext_py.step);
                run_py_smoke.step.dependOn(&install_init_py.step);
                run_py_smoke.step.dependOn(&install_rt_py.step);
                run_py_smoke.step.dependOn(&install_zidl_cdr_py.step);
                run_py_smoke.step.dependOn(&install_zzdds_py_ext.step);
                binding_smoke_step.dependOn(&run_py_smoke.step);

                if (install_builtin_py) |install| {
                    const run_py_builtin = b.addRunArtifact(py_launcher);
                    run_py_builtin.addDirectoryArg2(py_lib_dir, .{ .make_absolute = true });
                    run_py_builtin.addArgs(&.{ maybe_python.?, "-B" });
                    run_py_builtin.addFileArg(b.path("test/bindings/smoke/python_builtin_types.py"));
                    run_py_builtin.addDirectoryArg2(py_install_dir, .{ .make_absolute = true });
                    run_py_builtin.step.dependOn(zzdds_lib_install_step.?);
                    for ([_]*std.Build.Step{ &install_dcps_py.step, &install_ext_py.step, &install_init_py.step, &install_rt_py.step, &install_zidl_cdr_py.step, &install_zzdds_py_ext.step, install }) |dep| {
                        run_py_builtin.step.dependOn(dep);
                    }
                    binding_smoke_step.dependOn(&run_py_builtin.step);
                }

                const py_smoke_step = b.step("test-python-smoke", "Run end-to-end Python binding smoke test");
                py_smoke_step.dependOn(&run_py_smoke.step);

                if (dynamic_types) {
                    const gen_bench_py = b.addRunArtifact(zidl_exe);
                    gen_bench_py.addArgs(&.{ "-b", "python", "--plugin", "zzdds", "--plugin-path" });
                    gen_bench_py.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
                    gen_bench_py.addArg("-o");
                    const gen_bench_py_dir = gen_bench_py.addOutputDirectoryArg("zzdds-bench-filter-python");
                    gen_bench_py.addFileArg(bench_idl);
                    const run = b.addRunArtifact(py_launcher);
                    run.addDirectoryArg2(py_lib_dir, .{ .make_absolute = true });
                    run.addArgs(&.{
                        maybe_python.?,
                        "-B",
                        "-c",
                        "import sys; sys.path.insert(0, sys.argv[1]); sys.path.insert(0, sys.argv[2]); exec(open(sys.argv[3], encoding='utf-8').read(), {'__name__': '__main__'})",
                    });
                    run.addDirectoryArg2(py_install_dir, .{ .make_absolute = true });
                    run.addDirectoryArg(gen_bench_py_dir);
                    run.addFileArg(b.path("bench/filter/python_bench.py"));
                    if (bench_quick) run.addArg("--quick");
                    run.setEnvironmentVariable("ZZDDS_TEST_DOMAIN_BASE", b.fmt("{d}", .{dcps_test_domain}));
                    dcps_test_domain += 1;
                    run.step.dependOn(zzdds_lib_install_step.?);
                    for ([_]*std.Build.Step{ &install_dcps_py.step, &install_ext_py.step, &install_init_py.step, &install_rt_py.step, &install_zidl_cdr_py.step, &install_zzdds_py_ext.step }) |dep| run.step.dependOn(dep);
                    if (bench_last) |prev| run.step.dependOn(prev);
                    bench_last = &run.step;
                    bench_filter_step.dependOn(&run.step);
                }
            }
        } else {
            std.log.warn("Python.h not found — skipping _zzdds_py abi3 C extension", .{});
        }
    }

    if (rust_binding) {
        const gen_dcps_rs = b.addRunArtifact(zidl_exe);
        gen_dcps_rs.addArgs(&.{
            "-b",                         "rust",
            "--no-typesupport",           "--generate-interfaces",
            "--handle-retire-hook",       "zzdds_handle_retire",
            "--handle-retire-query",      "zzdds_handle_retire_is_retired",
            "--listener-failure-report",  "zzdds_listener_invocation_failed",
            "--rust-c-api-cdr-allocator", "-o",
        });
        const gen_rs_dir = gen_dcps_rs.addOutputDirectoryArg("zzdds-rust-binding");
        if (xtypes) gen_dcps_rs.addArgs(&.{ "-D", "ZZDDS_XTYPES" });
        gen_dcps_rs.addFileArg(dcps_idl);
        gen_only_step.dependOn(&gen_dcps_rs.step);

        const gen_zzdds_ext_rs = b.addRunArtifact(zidl_exe);
        gen_zzdds_ext_rs.addArgs(&.{
            "-b",                         "rust",
            "--no-typesupport",           "--generate-interfaces",
            "--rust-import-module",       "DDS=crate::dcps::DDS",
            "--handle-retire-hook",       "zzdds_handle_retire",
            "--handle-retire-query",      "zzdds_handle_retire_is_retired",
            "--listener-failure-report",  "zzdds_listener_invocation_failed",
            "--rust-c-api-cdr-allocator", "-I",
        });
        gen_zzdds_ext_rs.addDirectoryArg(b.path("idl"));
        gen_zzdds_ext_rs.addArg("-o");
        const gen_zzdds_ext_rs_dir = gen_zzdds_ext_rs.addOutputDirectoryArg("zzdds-ext-rust-binding");
        gen_zzdds_ext_rs.addFileArg(b.path("idl/zzdds.idl"));
        gen_only_step.dependOn(&gen_zzdds_ext_rs.step);

        // Built-in types (XTypes 1.3 §7.6.5) → zzdds::builtin_types, whose
        // root pulls in the generated codec and companion when they're built.
        const builtin_rs_root = b.addWriteFiles().add("builtin_types.rs", if (builtin_types)
            \\//! The built-in types of DDS-XTypes 1.3 §7.6.5 and Annex E. Every
            \\//! participant has them registered; the `*DataWriterOps` traits add
            \\//! Annex E's writer operations to their writers.
            \\
            \\#[path = "builtin_types_core.rs"]
            \\mod builtin_types;
            \\#[path = "builtin_types_zzdds.rs"]
            \\mod builtin_types_zzdds;
            \\
            \\pub use builtin_types_zzdds::DDS;
            \\
        else
            \\//! zzdds was built with `-Dbuiltin-types=false`: no built-in types.
            \\
        );
        var builtin_rs_files: [2]?std.Build.LazyPath = .{ null, null };
        if (builtin_types) {
            const gen_builtin_rs = b.addRunArtifact(zidl_exe);
            gen_builtin_rs.addArgs(&.{ "-b", "rust", "--plugin", "zzdds", "--plugin-path" });
            gen_builtin_rs.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
            gen_builtin_rs.addArg("-o");
            const dir = gen_builtin_rs.addOutputDirectoryArg("zzdds-builtin-rust");
            gen_builtin_rs.addFileArg(b.path("idl/builtin_types.idl"));
            gen_only_step.dependOn(&gen_builtin_rs.step);
            builtin_rs_files = .{ dir.path(b, "builtin_types.rs"), dir.path(b, "builtin_types_zzdds.rs") };
        }
        const builtin_rs_names = [_][]const u8{ "builtin_types_core.rs", "builtin_types_zzdds.rs" };

        // Install Cargo crates → zig-out/rust/zzdds/ and zig-out/rust/zidl-cdr/
        const manifest = std.mem.replaceOwned(u8, b.allocator, @embedFile("rust_runtime/Cargo.toml.in"), "@VERSION@", cargoVersion(b, package_version)) catch @panic("OOM");
        const cargo_file = b.addWriteFiles().add("Cargo.toml", manifest);
        const install_rs_cargo = b.addInstallFileWithDir(cargo_file, .{ .custom = "rust/zzdds" }, "Cargo.toml");
        const install_rs_build = b.addInstallFileWithDir(b.path("rust_runtime/build.rs"), .{ .custom = "rust/zzdds" }, "build.rs");
        const install_rs_lib = b.addInstallFileWithDir(b.path("rust_runtime/src/lib.rs"), .{ .custom = "rust/zzdds/src" }, "lib.rs");
        const install_rs_rt = b.addInstallFileWithDir(b.path("rust_runtime/src/runtime.rs"), .{ .custom = "rust/zzdds/src" }, "runtime.rs");
        const install_rs_dcps = b.addInstallFileWithDir(gen_rs_dir.path(b, "dcps.rs"), .{ .custom = "rust/zzdds/src" }, "dcps.rs");
        const install_rs_ext = b.addInstallFileWithDir(gen_zzdds_ext_rs_dir.path(b, "zzdds.rs"), .{ .custom = "rust/zzdds/src" }, "ext_gen.rs");
        const install_zidl_cdr_rs_toml = b.addInstallFileWithDir(
            zidl_dep.path("packages/zidl-cdr-rust/Cargo.toml"),
            .{ .custom = "rust/zidl-cdr" },
            "Cargo.toml",
        );
        const install_zidl_cdr_rs_src = b.addInstallDirectory(.{
            .source_dir = zidl_dep.path("packages/zidl-cdr-rust/src"),
            .install_dir = .{ .custom = "rust/zidl-cdr" },
            .install_subdir = "src",
        });
        b.getInstallStep().dependOn(&install_rs_cargo.step);
        b.getInstallStep().dependOn(&install_rs_build.step);
        b.getInstallStep().dependOn(&install_rs_lib.step);
        b.getInstallStep().dependOn(&install_rs_rt.step);
        b.getInstallStep().dependOn(&install_rs_dcps.step);
        b.getInstallStep().dependOn(&install_rs_ext.step);
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(builtin_rs_root, .{ .custom = "rust/zzdds/src" }, "builtin_types.rs").step);
        for (builtin_rs_files, builtin_rs_names) |file, name| if (file) |f| {
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(f, .{ .custom = "rust/zzdds/src" }, name).step);
        };
        b.getInstallStep().dependOn(&install_zidl_cdr_rs_toml.step);
        b.getInstallStep().dependOn(&install_zidl_cdr_rs_src.step);

        if (b.findProgram(.{ .names = &.{"rustc"} })) |rustc_path| {
            // Compile zidl_cdr rlib
            const build_zidl_cdr_rlib = b.addSystemCommand(&.{
                rustc_path,
                "--edition",
                "2021",
                "--crate-type",
                "rlib",
                "--crate-name",
                "zidl_cdr",
                "--cfg",
                "feature=\"std\"",
            });
            build_zidl_cdr_rlib.addFileArg(zidl_dep.path("packages/zidl-cdr-rust/src/lib.rs"));
            build_zidl_cdr_rlib.addArg("-o");
            const zidl_cdr_rlib = build_zidl_cdr_rlib.addOutputFileArg("libzidl_cdr.rlib");

            // Stage zzdds crate sources into a cache dir and compile libzzdds_rs.rlib
            const stage_zzdds_rs = b.addWriteFiles();
            const staged_lib_rs = stage_zzdds_rs.addCopyFile(b.path("rust_runtime/src/lib.rs"), "lib.rs");
            _ = stage_zzdds_rs.addCopyFile(b.path("rust_runtime/src/runtime.rs"), "runtime.rs");
            _ = stage_zzdds_rs.addCopyFile(gen_rs_dir.path(b, "dcps.rs"), "dcps.rs");
            _ = stage_zzdds_rs.addCopyFile(gen_zzdds_ext_rs_dir.path(b, "zzdds.rs"), "ext_gen.rs");
            _ = stage_zzdds_rs.addCopyFile(builtin_rs_root, "builtin_types.rs");
            for (builtin_rs_files, builtin_rs_names) |file, name| if (file) |f| {
                _ = stage_zzdds_rs.addCopyFile(f, name);
            };

            const build_zzdds_rlib = b.addSystemCommand(&.{
                rustc_path,
                "--edition",
                "2021",
                "--crate-type",
                "rlib",
                "--crate-name",
                "zzdds",
            });
            build_zzdds_rlib.addFileArg(staged_lib_rs);
            build_zzdds_rlib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            build_zzdds_rlib.addArg("-o");
            const zzdds_rlib = build_zzdds_rlib.addOutputFileArg("libzzdds_rs.rlib");

            // C layout probe static library verifying dcps.h / zzdds.h / zidl_allocator.h ABI
            const probe_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            probe_mod.addCSourceFile(.{
                .file = b.path("test/bindings/smoke/rust_layout_probe.c"),
                .flags = &.{
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-Wno-unused-command-line-argument",
                    "-fno-sanitize=undefined",
                    "-fno-stack-protector",
                },
            });
            probe_mod.addIncludePath(gen_c_dir_for_reuse.?);
            probe_mod.addIncludePath(gen_zzdds_c_dir_for_reuse.?);
            probe_mod.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
            const probe_lib = b.addLibrary(.{
                .name = "zzdds_rust_layout_probe",
                .linkage = .static,
                .root_module = probe_mod,
            });

            // Stage the core and companion as sibling Rust modules.
            const gen_smoke_rs = b.addRunArtifact(zidl_exe);
            gen_smoke_rs.addArgs(&.{ "-b", "rust", "--plugin", "zzdds", "--plugin-path" });
            gen_smoke_rs.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
            gen_smoke_rs.addArg("-o");
            const gen_smoke_rs_dir = gen_smoke_rs.addOutputDirectoryArg("zzdds-rust-binding-smoke");
            gen_smoke_rs.addFileArg(smoke_idl);

            const stage_smoke_rs = b.addWriteFiles();
            const staged_smoke_main = stage_smoke_rs.addCopyFile(b.path("test/bindings/smoke/rust_smoke.rs"), "rust_smoke.rs");
            _ = stage_smoke_rs.addCopyFile(gen_smoke_rs_dir.path(b, "binding_smoke.rs"), "binding_smoke.rs");
            _ = stage_smoke_rs.addCopyFile(gen_smoke_rs_dir.path(b, "binding_smoke_zzdds.rs"), "binding_smoke_zzdds.rs");

            const rs_lib_dir: std.Build.LazyPath = .{ .relative = .{
                .base = if (target.result.os.tag == .windows) .install_bin else .install_lib,
            } };
            const rs_link_dir: std.Build.LazyPath = .{ .relative = .{
                .base = .install_lib,
            } };

            const build_rust_smoke = b.addSystemCommand(&.{
                rustc_path,
                "--edition",
                "2021",
            });
            build_rust_smoke.addFileArg(staged_smoke_main);
            build_rust_smoke.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            build_rust_smoke.addPrefixedFileArg("--extern=zzdds=", zzdds_rlib);
            build_rust_smoke.addArg("-L");
            build_rust_smoke.addPrefixedDirectoryArg("native=", rs_link_dir);
            build_rust_smoke.addArgs(&.{ "-l", "zzdds" });
            if (target.result.os.tag == .windows) {
                // Native config parsing inside libzzdds needs more than MSVC's default 1 MiB stack.
                build_rust_smoke.addArgs(&.{ "-C", "link-arg=/STACK:8388608" });
            } else {
                build_rust_smoke.addArg("-C");
                build_rust_smoke.addPrefixedDirectoryArg("link-arg=-Wl,-rpath,", rs_lib_dir);
            }
            build_rust_smoke.addArg("-L");
            build_rust_smoke.addPrefixedDirectoryArg("native=", probe_lib.getEmittedBinDirectory());
            build_rust_smoke.addArgs(&.{ "-l", "static=zzdds_rust_layout_probe" });
            build_rust_smoke.addArg("-o");
            const rust_smoke_bin = build_rust_smoke.addOutputFileArg(
                if (target.result.os.tag == .windows) "zzdds-rust-smoke.exe" else "zzdds-rust-smoke",
            );
            build_rust_smoke.step.dependOn(&probe_lib.step);
            build_rust_smoke.step.dependOn(zzdds_lib_install_step.?);

            const rs_launcher = b.addExecutable(.{
                .name = "run-with-library-path-rs",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("tools/run_with_library_path.zig"),
                    .target = b.graph.host,
                    .optimize = .ReleaseSafe,
                }),
            });
            const run_rs_smoke = b.addRunArtifact(rs_launcher);
            run_rs_smoke.addDirectoryArg2(rs_lib_dir, .{ .make_absolute = true });
            run_rs_smoke.addFileArg(rust_smoke_bin);
            run_rs_smoke.step.dependOn(zzdds_lib_install_step.?);
            run_rs_smoke.step.dependOn(&install_rs_cargo.step);
            run_rs_smoke.step.dependOn(&install_rs_build.step);
            run_rs_smoke.step.dependOn(&install_rs_lib.step);
            run_rs_smoke.step.dependOn(&install_rs_rt.step);
            run_rs_smoke.step.dependOn(&install_rs_dcps.step);
            run_rs_smoke.step.dependOn(&install_rs_ext.step);
            run_rs_smoke.step.dependOn(&install_zidl_cdr_rs_toml.step);
            run_rs_smoke.step.dependOn(&install_zidl_cdr_rs_src.step);
            binding_smoke_step.dependOn(&run_rs_smoke.step);

            if (dynamic_types) {
                const gen_bench_rs = b.addRunArtifact(zidl_exe);
                gen_bench_rs.addArgs(&.{ "-b", "rust", "--plugin", "zzdds", "--plugin-path" });
                gen_bench_rs.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
                gen_bench_rs.addArg("-o");
                const gen_bench_rs_dir = gen_bench_rs.addOutputDirectoryArg("zzdds-bench-filter-rust");
                gen_bench_rs.addFileArg(bench_idl);
                const stage = b.addWriteFiles();
                const staged_main = stage.addCopyFile(b.path("bench/filter/rust_bench.rs"), "rust_bench.rs");
                _ = stage.addCopyFile(gen_bench_rs_dir.path(b, "bench_filter.rs"), "bench_filter.rs");
                _ = stage.addCopyFile(gen_bench_rs_dir.path(b, "bench_filter_zzdds.rs"), "bench_filter_zzdds.rs");
                const build_bench = b.addSystemCommand(&.{ rustc_path, "--edition", "2021" });
                if (optimize != .debug) build_bench.addArgs(&.{ "-C", "opt-level=3" });
                build_bench.addFileArg(staged_main);
                build_bench.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
                build_bench.addPrefixedFileArg("--extern=zzdds=", zzdds_rlib);
                build_bench.addArg("-L");
                build_bench.addPrefixedDirectoryArg("native=", rs_link_dir);
                build_bench.addArgs(&.{ "-l", "zzdds" });
                if (target.result.os.tag == .windows) {
                    build_bench.addArgs(&.{ "-C", "link-arg=/STACK:8388608" });
                } else {
                    build_bench.addArg("-C");
                    build_bench.addPrefixedDirectoryArg("link-arg=-Wl,-rpath,", rs_lib_dir);
                }
                build_bench.addArg("-o");
                const bench_bin = build_bench.addOutputFileArg(if (target.result.os.tag == .windows) "zzdds-rust-bench-filter.exe" else "zzdds-rust-bench-filter");
                build_bench.step.dependOn(zzdds_lib_install_step.?);
                const run = b.addRunArtifact(rs_launcher);
                run.addDirectoryArg2(rs_lib_dir, .{ .make_absolute = true });
                run.addFileArg(bench_bin);
                if (bench_quick) run.addArg("--quick");
                run.setEnvironmentVariable("ZZDDS_TEST_DOMAIN_BASE", b.fmt("{d}", .{dcps_test_domain}));
                dcps_test_domain += 1;
                run.step.dependOn(zzdds_lib_install_step.?);
                if (bench_last) |prev| run.step.dependOn(prev);
                bench_last = &run.step;
                bench_filter_step.dependOn(&run.step);
            }

            if (builtin_types) {
                const build_rust_builtin = b.addSystemCommand(&.{ rustc_path, "--edition", "2021" });
                build_rust_builtin.addFileArg(b.path("test/bindings/smoke/rust_builtin_types.rs"));
                build_rust_builtin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
                build_rust_builtin.addPrefixedFileArg("--extern=zzdds=", zzdds_rlib);
                // zzdds's own dependency, which this test doesn't name.
                build_rust_builtin.addArg("-L");
                build_rust_builtin.addPrefixedDirectoryArg("dependency=", zidl_cdr_rlib.dirname());
                build_rust_builtin.addArg("-L");
                build_rust_builtin.addPrefixedDirectoryArg("native=", rs_link_dir);
                build_rust_builtin.addArgs(&.{ "-l", "zzdds" });
                if (target.result.os.tag == .windows) {
                    build_rust_builtin.addArgs(&.{ "-C", "link-arg=/STACK:8388608" });
                } else {
                    build_rust_builtin.addArg("-C");
                    build_rust_builtin.addPrefixedDirectoryArg("link-arg=-Wl,-rpath,", rs_lib_dir);
                }
                build_rust_builtin.addArg("-o");
                const rust_builtin_bin = build_rust_builtin.addOutputFileArg(
                    if (target.result.os.tag == .windows) "zzdds-rust-builtin-types.exe" else "zzdds-rust-builtin-types",
                );
                build_rust_builtin.step.dependOn(zzdds_lib_install_step.?);
                const run_rs_builtin = b.addRunArtifact(rs_launcher);
                run_rs_builtin.addDirectoryArg2(rs_lib_dir, .{ .make_absolute = true });
                run_rs_builtin.addFileArg(rust_builtin_bin);
                run_rs_builtin.step.dependOn(zzdds_lib_install_step.?);
                binding_smoke_step.dependOn(&run_rs_builtin.step);
            }

            const rs_smoke_step = b.step("test-rust-smoke", "Run end-to-end Rust binding smoke test");
            rs_smoke_step.dependOn(&run_rs_smoke.step);
        } else {
            std.log.warn("rustc not found — skipping Rust binding smoke test", .{});
        }
    }

    // ── Unit tests ────────────────────────────────────────────────────────────

    // Shared by every DCPS test module (see `addTestRun` / test/support/domain.zig).
    // link_libc: it reads its env var via std.c.getenv.
    const test_domain_mod = b.createModule(.{
        .root_source_file = b.path("test/support/domain.zig"),
        .link_libc = true,
    });

    // Shared discovery/association race-test infrastructure (see
    // docs/design/discovery-association-race-testing.md). Available to every
    // DCPS test module alongside test_domain, same pattern.
    const sample_sequence_mod = b.createModule(.{
        .root_source_file = b.path("test/support/sample_sequence.zig"),
    });
    const mock_dcps_fixture_mod = b.createModule(.{
        .root_source_file = b.path("test/support/mock_dcps_fixture.zig"),
        .imports = &.{
            .{ .name = "zzdds", .module = zzdds_mod },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod },
        },
    });
    const manual_runtime_mod = b.createModule(.{
        .root_source_file = b.path("test/support/manual_runtime.zig"),
        .imports = &.{.{ .name = "zzdds", .module = zzdds_mod }},
    });

    const test_step = b.step("test", "Run Zenzen DDS tests");
    if (!freestanding) {
        const broker_mod = b.createModule(.{
            .root_source_file = b.path("tools/broker.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zzdds", .module = zzdds_mod }},
        });
        const broker = b.addExecutable(.{ .name = "zzdds-broker", .root_module = broker_mod });
        const install_broker = b.addInstallArtifact(broker, .{});
        const broker_step = b.step("broker", "Install the standalone discovery broker and example configuration");
        broker_step.dependOn(&install_broker.step);
        broker_step.dependOn(&b.addInstallFile(b.path("tools/broker.example.toml"), "share/zzdds/broker.example.toml").step);
        const broker_tests = b.addTest(.{ .name = "broker_tool_test", .root_module = broker_mod });
        test_step.dependOn(&b.addRunArtifact(broker_tests).step);
        test_step.dependOn(&broker.step);
    }
    // The Windows .def scanner runs on the host only for Windows targets;
    // its own tests run everywhere.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gen_windows_def.zig"),
        .target = b.graph.host,
    }) })).step);
    const zidl_plugin_tests = b.addTest(.{
        .name = "zidl_plugin_test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zidl_plugin/main.zig"),
            .target = b.graph.host,
        }),
    });
    const zidl_plugin_test_step = b.step("test-zidl-plugin", "Run zidl-gen-zzdds plugin unit tests");
    zidl_plugin_test_step.dependOn(&b.addRunArtifact(zidl_plugin_tests).step);
    test_step.dependOn(zidl_plugin_test_step);
    const inspect_step = b.step("resource-inspect", "Build offline plan validation and explicit multi-library inspection example");
    var inspector: ?*std.Build.Step.Compile = null;
    if (resource_authoring and typesupport_enabled) {
        const exe_inspect = b.addExecutable(.{ .name = "resource-inspect", .root_module = b.createModule(.{
            .root_source_file = b.path("examples/zig/resource-inspect/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zzdds", .module = zzdds_mod }},
        }) });
        inspector = exe_inspect;
        inspect_step.dependOn(&b.addInstallArtifact(exe_inspect, .{}).step);
        const offline = b.addRunArtifact(exe_inspect);
        offline.addArgs(&.{"validate"});
        offline.addFileArg(b.path("examples/zig/resource-inspect/reading.toml"));
        offline.addArgs(&.{ "--library", "project_a=/no-such-provider-a", "--library", "project_b=/no-such-provider-b", "--bind", "main/LibraryTest::Reading=project_b/LibraryTest::Reading", "--bind", "main/LibraryTest::Pulse=project_a/LibraryTest::Pulse" });
        const inspect_tests = b.step("test-resource-inspect", "Check offline validation and resolved plan output");
        inspect_tests.dependOn(&offline.step);
        const plan_output = b.addRunArtifact(exe_inspect);
        plan_output.addArg("plan");
        plan_output.addFileArg(b.path("examples/zig/resource-inspect/reading.toml"));
        plan_output.addArgs(&.{ "--library", "project_a=/no-such-provider-a", "--library", "project_b=/no-such-provider-b", "--bind", "main/LibraryTest::Reading=project_b/LibraryTest::Reading", "--bind", "main/LibraryTest::Pulse=project_a/LibraryTest::Pulse" });
        plan_output.expectStdErrMatch("writer reading topic=reading reliability=RELIABLE_RELIABILITY_QOS durability=VOLATILE_DURABILITY_QOS history_kind=KEEP_LAST_HISTORY_QOS depth=3 max_samples=24 max_instances=4 max_samples_per_instance=6 data_representation=XCDR2");
        plan_output.expectStdErrMatch("reader reading topic=reading reliability=BEST_EFFORT_RELIABILITY_QOS durability=VOLATILE_DURABILITY_QOS history_kind=KEEP_LAST_HISTORY_QOS depth=2 max_samples=30 max_instances=5 max_samples_per_instance=6 data_representation=XCDR2");
        inspect_tests.dependOn(&plan_output.step);
        test_step.dependOn(&plan_output.step);
        test_step.dependOn(&offline.step);
    } else inspect_step.dependOn(&b.addFail("Pass -Dresource-authoring=true -Dtypesupport-library=true").step);

    if (typesupport_mod) |ts| {
        const generator_override = b.option([]const u8, "typesupport-generator", "Absolute path to an alternate zidl generator");
        const generator: std.Build.LazyPath = if (generator_override) |path| blk: {
            if (!std.fs.path.isAbsolute(path)) @panic("-Dtypesupport-generator must be absolute");
            break :blk .{ .cwd_relative = path };
        } else zidl_exe.getEmittedBin();
        const library_test_step = b.step("test-typesupport-library", "Check immutable provider registration and generation retirement");
        if (typesupport_dynamic) {
            @import("examples/zig/typesupport-library/build.zig").addExample(b, zzdds_mod, generated_dcps_mod, generated_zzdds_mod, runtime.codec, runtime.bindings, ts, generator, target, optimize);
        } else {
            const fail = b.addFail("typesupport-example requires -Dtypesupport-dynamic=true");
            b.step("typesupport-example", "Build the dynamic typesupport example").dependOn(&fail.step);
        }
        const integration = @import("test/typesupport/build.zig").addTests(b, zzdds_mod, generated_dcps_mod, runtime.codec, runtime.bindings, ts, generator, target, optimize, typesupport_dynamic, resources_enabled, typesupport_package, inspector);
        library_test_step.dependOn(integration);
        test_step.dependOn(integration);
    }

    // Broker design evidence (docs/design/probes/README.md): the Python check re-derives the
    // independent wire vectors; the codec probe compiles the draft schema with the pinned
    // zidl and checks the generated codec reproduces them. Not part of `test`.
    const design_step = b.step("test-design-models", "Check the broker schema registry, wire vectors and generated codec");
    const design_run = b.addSystemCommand(&.{ "python3", "scripts/check_design_specs.py" });
    design_step.dependOn(&design_run.step);
    const broker_codec_test = b.addTest(.{
        .name = "broker_wire_codec",
        .root_module = b.createModule(.{
            .root_source_file = b.path("docs/design/probes/broker_wire_codec.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "wire", .module = b.createModule(.{
                    .root_source_file = broker_gen_path,
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{ .{ .name = "zidl_cdr", .module = runtime.codec }, .{ .name = "zidl_bindings", .module = runtime.bindings } },
                }) },
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
            },
        }),
    });
    design_step.dependOn(&b.addRunArtifact(broker_codec_test).step);

    // emit-tests: compile standalone test binaries using the default backend.
    const emit_tests_step = b.step("emit-tests", "Build standalone test binaries (default compiler backend)");

    // Library self-tests
    const zzdds_tests = b.addTest(.{
        .name = "zzdds_lib",
        .root_module = zzdds_mod,
    });
    const run_zzdds_tests = b.addRunArtifact(zzdds_tests);
    test_step.dependOn(&run_zzdds_tests.step);
    emit_tests_step.dependOn(&b.addInstallArtifact(zzdds_tests, .{
        .dest_dir = .{ .override = .{ .custom = "tests" } },
    }).step);

    // Fuzz corpus regression tests (corpus cases run as ordinary Zig tests).
    // For libFuzzer use: zig build-obj the fuzz file, then link with
    //   clang -fsanitize=fuzzer,address <obj> -lc -o fuzz_<name>
    const fuzz_test_files = [_][]const u8{
        "test/fuzz/fuzz_rtps_parser.zig",
        "test/fuzz/fuzz_plcdr.zig",
        "test/fuzz/fuzz_disc_codec.zig",
    };
    for (fuzz_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        test_step.dependOn(&b.addRunArtifact(t).step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    // `zig build test-fuzz` — compile-check fuzz targets. Corpus regression
    // runs under `zig build test` via ordinary Zig tests in test/fuzz/.
    // For actual fuzzing: take the .o produced by `zig build-obj` and link with
    //   clang -fsanitize=fuzzer,address <obj> -lc -o fuzz_<name>
    const fuzz_step = b.step("test-fuzz", "Compile-check fuzz targets (see test/fuzz/*.zig for libFuzzer usage)");
    for (fuzz_test_files) |src| {
        const fuzz_obj = b.addObject(.{
            .name = std.fs.path.stem(src),
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .optimize = .ReleaseSafe,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                },
            }),
        });
        fuzz_obj.root_module.link_libc = true;
        fuzz_step.dependOn(&fuzz_obj.step); // just build; no install
    }

    // Transport-layer tests.
    const transport_test_files = [_][]const u8{
        "test/transport/transport_interface_test.zig",
        "test/transport/lossy_transport_test.zig",
        "test/transport/tcp_transport_test.zig",
    };
    for (transport_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        test_step.dependOn(&b.addRunArtifact(t).step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    // Shared runtime tests (docs/design/concurrency/runtime.md). Also run under
    // TSan below: the hosted tests are where its gates are exercised.
    const runtime_test_files = [_][]const u8{
        "test/runtime/runtime_core_test.zig",
    };
    for (runtime_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        test_step.dependOn(&b.addRunArtifact(t).step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    // The runtime with DCPS endpoints, readiness and RTPS discovery.
    const runtime_dcps_test_files = [_][]const u8{
        "test/runtime/shared_runtime_test.zig",
        "test/runtime/readiness_test.zig",
        "test/runtime/rtps_discovery_test.zig",
    };
    for (runtime_dcps_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                    .{ .name = "zzdds_generated", .module = generated_dcps_mod },
                    .{ .name = "test_domain", .module = test_domain_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        test_step.dependOn(&addTestRun(b, t, &dcps_test_domain).step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    // Discovery-layer tests.
    const discovery_test_files = [_][]const u8{
        "test/discovery/spdp_lease_test.zig",
        "test/discovery/sedp_test.zig",
        "test/discovery/discovery_interface_test.zig",
        "test/discovery/wire_golden_test.zig",
    };
    for (discovery_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        test_step.dependOn(&b.addRunArtifact(t).step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    // Per-subsystem test runners.
    const rtps_test_files = [_][]const u8{
        "test/rtps/writer_sm_test.zig",
        "test/rtps/writer_resume_test.zig",
        "test/rtps/stateless_writer_test.zig",
        "test/rtps/writer_model_test.zig",
        "test/rtps/reader_sm_test.zig",
        "test/rtps/reader_model_test.zig",
        "test/rtps/sequence_number_test.zig",
        "test/rtps/mock_transport_test.zig",
        "test/rtps/frag_roundtrip_test.zig",
        "test/rtps/rtps_integration_test.zig",
    };
    for (rtps_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        test_step.dependOn(&b.addRunArtifact(t).step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    // DCPS-level integration tests (need both zzdds and zzdds_generated).
    const dcps_test_files = [_][]const u8{
        "test/dcps/loopback_test.zig",
        "test/dcps/wlp_loopback_test.zig",
        "test/dcps/type_lookup_loopback_test.zig",
        "test/dcps/api_test.zig",
        "test/dcps/mock_loopback_test.zig",
        "test/dcps/presentation_model_test.zig",
        "test/dcps/subscriber_model_test.zig",
        "test/dcps/ignore_test.zig",
        "test/dcps/unmatched_hold_test.zig",
        "test/dcps/match_generation_test.zig",
        "test/dcps/local_announcement_test.zig",
        "test/dcps/intraprocess_test.zig",
        "test/dcps/qos_runtime_test.zig",
        "test/dcps/instance_lifecycle_test.zig",
        "test/dcps/read_take_test.zig",
        "test/dcps/cft_test.zig",
        "test/dcps/matched_status_test.zig",
        "test/dcps/listener_lock_test.zig",
        "test/dcps/listener_replacement_test.zig",
        "test/dcps/listener_fallback_test.zig",
        "test/dcps/status_claim_test.zig",
        "test/dcps/inconsistent_topic_test.zig",
        "test/dcps/sample_rejected_test.zig",
        "test/dcps/type_support_test.zig",
        "test/dcps/builtin_types_test.zig",
        "test/dcps/get_field_refresh_test.zig",
        "test/c_abi/typesupport_test.zig",
        "test/c_abi/bootstrap_test.zig",
        "test/c_abi/execution_runtime_test.zig",
        "test/dcps/entity_routing_test.zig",
        "test/dcps/coherent_sets_test.zig",
        "test/dcps/wait_for_historical_test.zig",
        "test/dcps/waitset_test.zig",
        "test/dcps/waitset_lifecycle_test.zig",
        "test/dcps/pubsub_vtable_test.zig",
        "test/dcps/topic_vtable_test.zig",
        "test/dcps/reader_vtable_test.zig",
        "test/dcps/factory_vtable_test.zig",
        "test/dcps/participant_vtable_test.zig",
        "test/dcps/broker_client_test.zig",
        "test/dcps/writer_vtable_test.zig",
        "test/dcps/handle_retirement_test.zig",
        "test/dcps/discovery_race_test.zig",
        "test/dcps/constrained_profile_test.zig",
        "test/dcps/nil_vtable_test.zig",
    };
    const resource_test_step = b.step("test-resource-construction", "Test programmatic resource resolution and construction (requires -Dresource-construction=true)");
    for (dcps_test_files) |src| {
        if (!type_lookup and std.mem.eql(u8, src, "test/dcps/type_lookup_loopback_test.zig")) continue;
        if (!builtin_types and std.mem.eql(u8, src, "test/dcps/builtin_types_test.zig")) continue;
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                    .{ .name = "zzdds_generated", .module = generated_dcps_mod },
                    .{ .name = "zidl_cdr", .module = runtime.codec },
                    .{ .name = "zidl_bindings", .module = runtime.bindings },
                    .{ .name = "test_domain", .module = test_domain_mod },
                    .{ .name = "sample_sequence", .module = sample_sequence_mod },
                    .{ .name = "mock_dcps_fixture", .module = mock_dcps_fixture_mod },
                    .{ .name = "manual_runtime", .module = manual_runtime_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        const run = addTestRun(b, t, &dcps_test_domain);
        test_step.dependOn(&run.step);
        if (std.mem.eql(u8, src, "test/c_abi/typesupport_test.zig") or std.mem.eql(u8, src, "test/dcps/type_support_test.zig")) {
            b.step(if (std.mem.eql(u8, src, "test/c_abi/typesupport_test.zig")) "test-c-abi-typesupport" else "test-native-typesupport", "Check typesupport registration and checked admission").dependOn(&run.step);
        }
        if (std.mem.eql(u8, src, "test/dcps/wlp_loopback_test.zig")) {
            b.step("test-wlp-loopback", "Check writer liveliness over loopback UDP").dependOn(&run.step);
        }
        if (std.mem.eql(u8, src, "test/dcps/type_lookup_loopback_test.zig")) {
            b.step("test-type-lookup-loopback", "Fetch and compare peers' types with TypeLookup over loopback UDP").dependOn(&run.step);
        }
        if (std.mem.eql(u8, src, "test/dcps/handle_retirement_test.zig")) {
            b.step("test-handle-retirement", "Check logical handle retirement and deferred entity cleanup").dependOn(&run.step);
        }
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    {
        // Read view types over a live reader, in Zig: the generated take_view
        // against the real stack (as c_view_smoke and cpp_view_smoke do).
        const step = b.step("test-zig-view-take", "Check the generated Zig take_view over a live reader");
        const gen = b.addRunArtifact(zidl_exe);
        gen.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
        gen.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
        gen.addArgs(&.{ "--generate-views", "-o" });
        const dir = gen.addOutputDirectoryArg("zig-view-smoke");
        gen.addFileArg(b.path("test/bindings/smoke/view_smoke.idl"));
        const view_smoke_mod = b.createModule(.{
            .root_source_file = dir.path(b, "view_smoke_zzdds.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod },
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
            },
        });
        const t = b.addTest(.{
            .name = "view_take_test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/dcps/view_take_test.zig"),
                .target = target,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                    .{ .name = "zzdds_generated", .module = generated_dcps_mod },
                    .{ .name = "test_domain", .module = test_domain_mod },
                    .{ .name = "view_smoke", .module = view_smoke_mod },
                },
            }),
        });
        const run = addTestRun(b, t, &dcps_test_domain);
        step.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }

    {
        // zidl's generated XTypes metadata, registered and served.
        const step = b.step("test-xtypes-metadata", "Check generated TypeInformation and TypeObjects register and are served");
        const gen = b.addRunArtifact(zidl_exe);
        gen.addArgs(&.{ "-b", "zig", "-o" });
        const dir = gen.addOutputDirectoryArg("xtypes-metadata");
        gen.addFileArg(b.path("test/xtypes/recursive_types.idl"));
        const types_mod = b.createModule(.{
            .root_source_file = dir.path(b, "recursive_types.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
            },
        });
        const t = b.addTest(.{
            .name = "xtypes_metadata_test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/xtypes/xtypes_metadata_test.zig"),
                .target = target,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                    .{ .name = "recursive_types", .module = types_mod },
                },
            }),
        });
        const run = b.addRunArtifact(t);
        step.dependOn(&run.step);
        test_step.dependOn(&run.step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    // Type assignability, judged on zidl's generated TypeObjects. The
    // generated module is shared with the LLVM coverage build below.
    const assignability_types_dir = blk: {
        const gen = b.addRunArtifact(zidl_exe);
        gen.addArgs(&.{ "-b", "zig", "-o" });
        const dir = gen.addOutputDirectoryArg("xtypes-assignability");
        gen.addFileArg(b.path("test/xtypes/assignability_types.idl"));
        break :blk dir;
    };
    {
        const step = b.step("test-xtypes-assignability", "Check type assignability on generated TypeObjects");
        const dir = assignability_types_dir;
        const types_mod = b.createModule(.{
            .root_source_file = dir.path(b, "assignability_types.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
            },
        });
        const t = b.addTest(.{
            .name = "xtypes_assignability_test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/xtypes/assignability_test.zig"),
                .target = target,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                    .{ .name = "assignability_types", .module = types_mod },
                },
            }),
        });
        const run = b.addRunArtifact(t);
        step.dependOn(&run.step);
        test_step.dependOn(&run.step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    }

    // The dynamic view, against the plugin's generated field getters. The
    // generated module is shared with the LLVM coverage build below.
    // The dynamic view against generated getters, then through readers.
    const dynamic_test_files = [_]struct { name: []const u8, src: []const u8 }{
        .{ .name = "xtypes_dynamic_view_test", .src = "test/xtypes/dynamic_view_test.zig" },
        .{ .name = "dcps_dynamic_filter_test", .src = "test/dcps/dynamic_filter_test.zig" },
    };
    const dynamic_view_types_dir = blk: {
        const gen = b.addRunArtifact(zidl_exe);
        gen.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
        gen.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
        gen.addArg("-o");
        const dir = gen.addOutputDirectoryArg("xtypes-dynamic-view");
        gen.addFileArg(b.path("test/xtypes/dynamic_view_types.idl"));
        break :blk dir;
    };
    {
        const step = b.step("test-xtypes-dynamic", "Check the dynamic view against generated field getters");
        const types_mod = b.createModule(.{
            .root_source_file = dynamic_view_types_dir.path(b, "dynamic_view_types_zzdds.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
                .{ .name = "zzdds", .module = zzdds_mod },
            },
        });
        for (dynamic_test_files) |f| {
            // Readers read through the view only with -Ddynamic-types.
            if (!dynamic_types and std.mem.eql(u8, f.name, "dcps_dynamic_filter_test")) continue;
            const t = b.addTest(.{
                .name = f.name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(f.src),
                    .target = target,
                    .link_libc = true,
                    .imports = &.{
                        .{ .name = "zzdds", .module = zzdds_mod },
                        .{ .name = "zzdds_generated", .module = generated_dcps_mod },
                        .{ .name = "zidl_cdr", .module = runtime.codec },
                        .{ .name = "test_domain", .module = test_domain_mod },
                        .{ .name = "dynamic_view_types", .module = types_mod },
                        .{ .name = "manual_runtime", .module = manual_runtime_mod },
                    },
                }),
            });
            const run = b.addRunArtifact(t);
            step.dependOn(&run.step);
            test_step.dependOn(&run.step);
            emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
                .dest_dir = .{ .override = .{ .custom = "tests" } },
            }).step);
        }
    }
    // The Zig filter benchmark; the C and C++ ones are with their bindings.
    if (dynamic_types) {
        const gen = b.addRunArtifact(zidl_exe);
        gen.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
        gen.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
        gen.addArg("-o");
        const dir = gen.addOutputDirectoryArg("bench-filter-zig");
        gen.addFileArg(bench_idl);
        const types_mod = b.createModule(.{
            .root_source_file = dir.path(b, "bench_filter_zzdds.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
                .{ .name = "zzdds", .module = zzdds_mod },
            },
        });
        const bench = b.addExecutable(.{
            .name = "zzdds_zig_bench_filter",
            .root_module = b.createModule(.{
                .root_source_file = b.path("bench/filter/zig_bench.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                    .{ .name = "zzdds_generated", .module = generated_dcps_mod },
                    .{ .name = "zidl_cdr", .module = runtime.codec },
                    .{ .name = "bench_filter_types", .module = types_mod },
                },
            }),
        });
        const run = b.addRunArtifact(bench);
        if (bench_quick) run.addArg("--quick");
        if (bench_last) |prev| run.step.dependOn(prev);
        bench_last = &run.step;
        bench_filter_step.dependOn(&run.step);
    }
    {
        const step = b.step("test-checked-admission-generated", "Check generated native callbacks at legacy ingress");
        const gen = b.addRunArtifact(zidl_exe);
        gen.addArgs(&.{ "-b", "c", "-o" });
        const dir = gen.addOutputDirectoryArg("checked-admission-c");
        gen.addFileArg(b.path("test/c_abi/admission.idl"));
        // Imports typesupport_test.zig's Fixture, so it takes that file's imports.
        const m = b.createModule(.{ .root_source_file = b.path("test/c_abi/generated_admission_test.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &.{
            .{ .name = "zzdds", .module = zzdds_mod },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod },
            .{ .name = "zidl_cdr", .module = runtime.codec },
            .{ .name = "zidl_bindings", .module = runtime.bindings },
            .{ .name = "test_domain", .module = test_domain_mod },
            .{ .name = "manual_runtime", .module = manual_runtime_mod },
        } });
        m.addCSourceFile(.{ .file = dir.path(b, "admission_cdr.c"), .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" } });
        m.addIncludePath(dir);
        m.addIncludePath(zidl_dep.path("packages/zidl-cdr/include"));
        const library = cdr_lib orelse cdrLibrary(b, zidl_dep, runtime.codec, target, optimize, sanitize_thread);
        linkCdr(m, library);
        const t = b.addTest(.{ .name = "checked-admission-generated", .root_module = m });
        const run = addTestRun(b, t, &dcps_test_domain);
        step.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }

    var resource_probe_mod: ?*std.Build.Module = null;
    var resource_probe_source: ?std.Build.LazyPath = null;
    if (resources_enabled) {
        const gen_probe = b.addRunArtifact(zidl_exe);
        gen_probe.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
        gen_probe.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
        gen_probe.addArg("-o");
        const probe_dir = gen_probe.addOutputDirectoryArg("resource-probe");
        gen_probe.addFileArg(b.path("test/resources/resource_probe.idl"));
        resource_probe_source = probe_dir.path(b, "resource_probe_zzdds.zig");
        const probe_mod = b.createModule(.{
            .root_source_file = resource_probe_source.?,
            .target = target,
            .optimize = optimize,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod },
                .{ .name = "zidl_cdr", .module = runtime.codec },
                .{ .name = "zidl_bindings", .module = runtime.bindings },
            },
        });
        resource_probe_mod = probe_mod;
        const t = b.addTest(.{
            .name = "resource_construction_test",
            .use_llvm = if (sanitize_thread) true else null,
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/dcps/resource_construction_test.zig"),
                .target = target,
                .optimize = optimize,
                .sanitize_thread = sanitize_thread,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod },
                    .{ .name = "test_domain", .module = test_domain_mod },
                    .{ .name = "resource_probe", .module = probe_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        const run = addTestRun(b, t, &dcps_test_domain);
        resource_test_step.dependOn(&run.step);
        test_step.dependOn(&run.step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
    } else {
        resource_test_step.dependOn(&b.addFail("Pass -Dresource-construction=true to run resource construction tests").step);
    }

    const authoring_tests = b.step("test-resource-authoring", "Test strict TOML authoring and profile resolution");
    if (resource_authoring) {
        const t = b.addTest(.{ .name = "resource_authoring_test", .use_llvm = if (sanitize_thread) true else null, .root_module = b.createModule(.{
            .root_source_file = b.path("test/dcps/resource_authoring_test.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zzdds", .module = zzdds_mod }, .{ .name = "test_domain", .module = test_domain_mod }, .{ .name = "resource_probe", .module = resource_probe_mod.? } },
        }) });
        t.root_module.link_libc = true;
        const run = addTestRun(b, t, &dcps_test_domain);
        authoring_tests.dependOn(&run.step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
        }).step);
        authoring_tests.dependOn(resource_test_step);
        test_step.dependOn(&run.step);
    } else authoring_tests.dependOn(&b.addFail("Pass -Dresource-authoring=true; see docs/resource-authoring.md").step);

    const config_tests = b.step("test-config-authoring", "Check runtime config migration");
    if (config_authoring) {
        const t = b.addTest(.{ .name = "config_migration_test", .use_llvm = if (sanitize_thread) true else null, .root_module = b.createModule(.{
            .root_source_file = b.path("test/config/migration_test.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = sanitize_thread,
            .imports = &.{.{ .name = "zzdds", .module = zzdds_mod }},
        }) });
        t.root_module.link_libc = true;
        const run = b.addRunArtifact(t);
        run.setCwd(b.path("."));
        config_tests.dependOn(&run.step);
        test_step.dependOn(&run.step);
        if (resource_authoring) authoring_tests.dependOn(&run.step);
        emit_tests_step.dependOn(&b.addInstallArtifact(t, .{ .dest_dir = .{ .override = .{ .custom = "tests" } } }).step);
    } else config_tests.dependOn(&b.addFail("Pass -Dconfig-authoring=true").step);

    // `zig build emit-tests-llvm` — like emit-tests above, but every binary
    // is forced onto the LLVM backend (see the identical .use_llvm = true
    // rationale on zzdds_tests_tsan below: Zig 0.16's self-hosted backend
    // for Debug/x86_64 emits DWARF that external tools misparse). Confirmed
    // empirically for Valgrind specifically: a self-hosted-backend
    // api_test binary produced 250k+ "DWARF2 reader: Badly formed extended
    // line op" warning lines under `valgrind --quiet`; the identical
    // source rebuilt with use_llvm=true produced zero. Rechecked with Zig
    // 0.17.0 and Valgrind 3.24.0: api_test still emits 162k+ DWARF warnings
    // with the default backend and none with LLVM. This is the same
    // parsing issue seen by kcov with stock libdw. Both Valgrind and the
    // coverage job now use this LLVM step; kcov no longer needs a patched
    // elfutils build. Installs to zig-out/tests-llvm/ (not tests/) so it
    // cannot collide with emit-tests' default-backend binaries.
    //
    // Also uses a "baseline" CPU model, not the plain `target` (native) used
    // everywhere else -- confirmed empirically that LLVM's default
    // -mcpu=native codegen for this host emits SIMD instructions Valgrind's
    // synthetic CPU cannot execute (SIGILL, illegal instruction), hit deep
    // inside Zig's *own* stdlib (debug.SelfInfo.Elf / Io.Threaded.pathToPosix
    // -- the panic/stack-trace-printing machinery linked into every binary,
    // not zzdds's own code), across ~10 of the 47 test binaries. The
    // self-hosted backend never hit this because it's deliberately more
    // conservative about which CPU features it targets even for "native".
    // A parallel module graph (mirroring zzdds_mod_tsan et al. below, same
    // reason: a module's target can't be swapped after construction) rebuilds
    // zidl_bindings/generated code/zzdds itself against this safer target -- the
    // *codegen outputs* (gen_output_dir, generated_zzdds_root,
    // gen_rtps_disc_dir) are reused unchanged; only recompilation differs.
    const target_llvm_safe = b.resolveTargetQuery(.{ .cpu_model = .baseline });

    const zidl_dep_llvm_safe = b.dependency("zidl", .{
        .target = target_llvm_safe,
        .optimize = optimize,
    });
    const runtime_llvm_safe = runtimeModules(b, zidl_dep, zidl_dep_llvm_safe, target_llvm_safe, optimize, false);
    const cdr_lib_llvm_safe = if (need_c_abi) cdrLibrary(b, zidl_dep, runtime_llvm_safe.codec, target_llvm_safe, optimize, false) else null;

    const generated_dcps_mod_llvm_safe = b.createModule(.{
        .root_source_file = gen_output_dir.path(b, "dcps.zig"),
        .target = target_llvm_safe,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
            .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings },
        },
    });

    const generated_zzdds_mod_llvm_safe = b.createModule(.{
        .root_source_file = generated_zzdds_root,
        .target = target_llvm_safe,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
            .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod_llvm_safe },
        },
    });

    const generated_rtps_disc_mod_llvm_safe = b.createModule(.{
        .root_source_file = gen_rtps_disc_dir.path(b, "rtps_discovery.zig"),
        .target = target_llvm_safe,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
            .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings },
        },
    });

    const zzdds_mod_llvm_safe = b.addModule("zzdds_llvm_safe", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target_llvm_safe,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
            .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod_llvm_safe },
            .{ .name = "zzdds_ext_generated", .module = generated_zzdds_mod_llvm_safe },
            .{ .name = "zzdds_disc_generated", .module = generated_rtps_disc_mod_llvm_safe },
            .{ .name = "zzdds_broker_generated", .module = b.createModule(.{
                .root_source_file = broker_gen_path,
                .target = target_llvm_safe,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
                    .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings },
                },
            }) },
        },
    });
    zzdds_mod_llvm_safe.addOptions("build_options", build_options);
    generated_dcps_mod_llvm_safe.addImport("zzdds_provider", zzdds_mod_llvm_safe);
    if (builtin_types) addBuiltinTypes(b, gen_builtin_dir, zzdds_mod_llvm_safe);
    generated_zzdds_mod_llvm_safe.addImport("zzdds_provider", zzdds_mod_llvm_safe);
    if (resource_authoring_source) |source| zzdds_mod_llvm_safe.addImport("resource_authoring_generated", b.createModule(.{
        .root_source_file = source,
        .target = target_llvm_safe,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec }, .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings } },
    }));
    if (typesupport_enabled) zzdds_mod_llvm_safe.addImport("zidl_typesupport", typesupportModule(b, typesupport_package, target_llvm_safe, optimize, runtime_llvm_safe.codec));
    zzdds_mod_llvm_safe.link_libc = true;
    if (need_c_abi) linkCdr(zzdds_mod_llvm_safe, cdr_lib_llvm_safe.?);
    if (target_llvm_safe.result.os.tag == .windows) {
        zzdds_mod_llvm_safe.linkSystemLibrary("ws2_32", .{});
        zzdds_mod_llvm_safe.linkSystemLibrary("bcryptprimitives", .{});
        zzdds_mod_llvm_safe.linkSystemLibrary("advapi32", .{});
    }

    const emit_tests_llvm_step = b.step("emit-tests-llvm", "Build test binaries (LLVM backend, baseline CPU) for Valgrind and kcov");

    if (config_authoring) {
        const t = b.addTest(.{
            .name = "config_migration_test",
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/config/migration_test.zig"),
                .target = target_llvm_safe,
                .optimize = optimize,
                .imports = &.{.{ .name = "zzdds", .module = zzdds_mod_llvm_safe }},
            }),
        });
        t.root_module.link_libc = true;
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    if (resource_probe_source) |source| {
        const probe = b.createModule(.{
            .root_source_file = source,
            .target = target_llvm_safe,
            .optimize = optimize,
            .imports = &.{ .{ .name = "zzdds", .module = zzdds_mod_llvm_safe }, .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec }, .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings } },
        });
        inline for (.{ "resource_construction_test", "resource_authoring_test" }) |name| {
            if (!std.mem.eql(u8, name, "resource_authoring_test") or resource_authoring) {
                const t = b.addTest(.{
                    .name = name,
                    .use_llvm = true,
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("test/dcps/" ++ name ++ ".zig"),
                        .target = target_llvm_safe,
                        .optimize = optimize,
                        .imports = &.{ .{ .name = "zzdds", .module = zzdds_mod_llvm_safe }, .{ .name = "test_domain", .module = test_domain_mod }, .{ .name = "resource_probe", .module = probe } },
                    }),
                });
                t.root_module.link_libc = true;
                emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
                    .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
                }).step);
            }
        }
    }

    const zzdds_tests_llvm = b.addTest(.{
        .name = "zzdds_lib",
        .root_module = zzdds_mod_llvm_safe,
        .use_llvm = true,
    });
    emit_tests_llvm_step.dependOn(&b.addInstallArtifact(zzdds_tests_llvm, .{
        .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
    }).step);

    const zidl_plugin_tests_llvm = b.addTest(.{
        .name = "zidl_plugin_test",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zidl_plugin/main.zig"),
            .target = target_llvm_safe,
            .optimize = optimize,
        }),
    });
    emit_tests_llvm_step.dependOn(&b.addInstallArtifact(zidl_plugin_tests_llvm, .{
        .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
    }).step);

    {
        const types_mod = b.createModule(.{
            .root_source_file = assignability_types_dir.path(b, "assignability_types.zig"),
            .target = target_llvm_safe,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
                .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings },
            },
        });
        const t = b.addTest(.{
            .name = "xtypes_assignability_test",
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/xtypes/assignability_test.zig"),
                .target = target_llvm_safe,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                    .{ .name = "assignability_types", .module = types_mod },
                },
            }),
        });
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    {
        const types_mod = b.createModule(.{
            .root_source_file = dynamic_view_types_dir.path(b, "dynamic_view_types_zzdds.zig"),
            .target = target_llvm_safe,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
                .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings },
                .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
            },
        });
        for (dynamic_test_files) |f| {
            // Readers read through the view only with -Ddynamic-types.
            if (!dynamic_types and std.mem.eql(u8, f.name, "dcps_dynamic_filter_test")) continue;
            const t = b.addTest(.{
                .name = f.name,
                .use_llvm = true,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(f.src),
                    .target = target_llvm_safe,
                    .optimize = optimize,
                    .link_libc = true,
                    .imports = &.{
                        .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                        .{ .name = "zzdds_generated", .module = generated_dcps_mod_llvm_safe },
                        .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
                        .{ .name = "test_domain", .module = test_domain_mod },
                        .{ .name = "dynamic_view_types", .module = types_mod },
                        .{ .name = "manual_runtime", .module = b.createModule(.{
                            .root_source_file = b.path("test/support/manual_runtime.zig"),
                            .imports = &.{.{ .name = "zzdds", .module = zzdds_mod_llvm_safe }},
                        }) },
                    },
                }),
            });
            emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
                .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
            }).step);
        }
    }

    for (fuzz_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target_llvm_safe,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                },
            }),
        });
        t.root_module.link_libc = true;
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    for (transport_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target_llvm_safe,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                },
            }),
        });
        t.root_module.link_libc = true;
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    for (discovery_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target_llvm_safe,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                },
            }),
        });
        t.root_module.link_libc = true;
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    for (rtps_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target_llvm_safe,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                },
            }),
        });
        t.root_module.link_libc = true;
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    const mock_dcps_fixture_mod_llvm_safe = b.createModule(.{
        .root_source_file = b.path("test/support/mock_dcps_fixture.zig"),
        .imports = &.{
            .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod_llvm_safe },
        },
    });
    const manual_runtime_mod_llvm_safe = b.createModule(.{
        .root_source_file = b.path("test/support/manual_runtime.zig"),
        .imports = &.{.{ .name = "zzdds", .module = zzdds_mod_llvm_safe }},
    });

    for (dcps_test_files) |src| {
        if (!type_lookup and std.mem.eql(u8, src, "test/dcps/type_lookup_loopback_test.zig")) continue;
        if (!builtin_types and std.mem.eql(u8, src, "test/dcps/builtin_types_test.zig")) continue;
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target_llvm_safe,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                    .{ .name = "zzdds_generated", .module = generated_dcps_mod_llvm_safe },
                    .{ .name = "zidl_cdr", .module = runtime_llvm_safe.codec },
                    .{ .name = "zidl_bindings", .module = runtime_llvm_safe.bindings },
                    .{ .name = "test_domain", .module = test_domain_mod },
                    .{ .name = "sample_sequence", .module = sample_sequence_mod },
                    .{ .name = "mock_dcps_fixture", .module = mock_dcps_fixture_mod_llvm_safe },
                    .{ .name = "manual_runtime", .module = manual_runtime_mod_llvm_safe },
                },
            }),
        });
        t.root_module.link_libc = true;
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    for (runtime_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target_llvm_safe,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                },
            }),
        });
        t.root_module.link_libc = true;
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    // The runtime with DCPS endpoints, as in `test`: without it coverage misses the
    // listener lanes and most of the runtime core.
    for (runtime_dcps_test_files) |src| {
        const t = b.addTest(.{
            .name = std.fs.path.stem(src),
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target_llvm_safe,
                .imports = &.{
                    .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                    .{ .name = "zzdds_generated", .module = generated_dcps_mod_llvm_safe },
                    .{ .name = "test_domain", .module = test_domain_mod },
                },
            }),
        });
        t.root_module.link_libc = true;
        emit_tests_llvm_step.dependOn(&b.addInstallArtifact(t, .{
            .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
        }).step);
    }

    // ── TSan test step ────────────────────────────────────────────────────────
    // `zig build test-tsan` — compile and run tests with ThreadSanitizer enabled.
    // Covers concurrency in state machines, WaitSet, and discovery code.

    const tsan_step = b.step("test-tsan", "Run Zenzen DDS tests under ThreadSanitizer");

    const zidl_dep_tsan = b.dependency("zidl", .{
        .target = target,
        .optimize = optimize,
        .@"sanitize-thread" = true,
    });
    const runtime_tsan = runtimeModules(b, zidl_dep, zidl_dep_tsan, target, optimize, true);
    const cdr_lib_tsan = if (need_c_abi) cdrLibrary(b, zidl_dep, runtime_tsan.codec, target, optimize, true) else null;

    const generated_dcps_mod_tsan = b.createModule(.{
        .root_source_file = gen_output_dir.path(b, "dcps.zig"),
        .target = target,
        .sanitize_thread = true,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime_tsan.codec },
            .{ .name = "zidl_bindings", .module = runtime_tsan.bindings },
        },
    });

    const generated_zzdds_mod_tsan = b.createModule(.{
        .root_source_file = generated_zzdds_root,
        .target = target,
        .sanitize_thread = true,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime_tsan.codec },
            .{ .name = "zidl_bindings", .module = runtime_tsan.bindings },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod_tsan },
        },
    });

    const generated_rtps_disc_mod_tsan = b.createModule(.{
        .root_source_file = gen_rtps_disc_dir.path(b, "rtps_discovery.zig"),
        .target = target,
        .sanitize_thread = true,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime_tsan.codec },
            .{ .name = "zidl_bindings", .module = runtime_tsan.bindings },
        },
    });

    const zzdds_mod_tsan = b.addModule("zzdds_tsan", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = true,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtime_tsan.codec },
            .{ .name = "zidl_bindings", .module = runtime_tsan.bindings },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod_tsan },
            .{ .name = "zzdds_ext_generated", .module = generated_zzdds_mod_tsan },
            .{ .name = "zzdds_disc_generated", .module = generated_rtps_disc_mod_tsan },
            .{ .name = "zzdds_broker_generated", .module = b.createModule(.{
                .root_source_file = broker_gen_path,
                .target = target,
                .sanitize_thread = true,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtime_tsan.codec },
                    .{ .name = "zidl_bindings", .module = runtime_tsan.bindings },
                },
            }) },
        },
    });
    zzdds_mod_tsan.addOptions("build_options", build_options);
    generated_dcps_mod_tsan.addImport("zzdds_provider", zzdds_mod_tsan);
    if (builtin_types) addBuiltinTypes(b, gen_builtin_dir, zzdds_mod_tsan);
    generated_zzdds_mod_tsan.addImport("zzdds_provider", zzdds_mod_tsan);
    if (resource_authoring_source) |source| zzdds_mod_tsan.addImport("resource_authoring_generated", b.createModule(.{
        .root_source_file = source,
        .target = target,
        .optimize = optimize,
        .sanitize_thread = true,
        .imports = &.{ .{ .name = "zidl_cdr", .module = runtime_tsan.codec }, .{ .name = "zidl_bindings", .module = runtime_tsan.bindings } },
    }));
    if (typesupport_enabled) zzdds_mod_tsan.addImport("zidl_typesupport", typesupportModule(b, typesupport_package, target, optimize, runtime_tsan.codec));
    zzdds_mod_tsan.link_libc = true;
    if (need_c_abi) linkCdr(zzdds_mod_tsan, cdr_lib_tsan.?);

    // Library self-tests (TSan)
    //
    // .use_llvm = true is required on every Compile step below: Zig 0.16's
    // default self-hosted backend for Debug/x86_64 accepts sanitize_thread
    // but doesn't actually instrument anything under it (confirmed
    // empirically -- a deliberate unsynchronized two-thread race went
    // completely undetected without this, and was caught immediately with
    // it). This whole block only exists for the test-tsan step, so forcing
    // LLVM here unconditionally (no flag gating needed) is correct.
    const zzdds_tests_tsan = b.addTest(.{ .root_module = zzdds_mod_tsan, .use_llvm = true });
    tsan_step.dependOn(&b.addRunArtifact(zzdds_tests_tsan).step);

    // RTPS tests (TSan) — writer_sm, reader_sm exercise concurrent send/recv
    for (rtps_test_files) |src| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .sanitize_thread = true,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod_tsan },
            },
        }), .use_llvm = true });
        t.root_module.link_libc = true;
        tsan_step.dependOn(&b.addRunArtifact(t).step);
    }

    // Shared runtime tests (TSan) — hosted workers and submitting threads
    for (runtime_test_files) |src| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .sanitize_thread = true,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod_tsan },
            },
        }), .use_llvm = true });
        t.root_module.link_libc = true;
        tsan_step.dependOn(&b.addRunArtifact(t).step);
    }

    // The runtime with DCPS endpoints (TSan), as in `test`.
    var tsan_dcps_test_domain: u32 = 1;
    for (runtime_dcps_test_files) |src| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .sanitize_thread = true,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod_tsan },
                .{ .name = "zzdds_generated", .module = generated_dcps_mod_tsan },
                .{ .name = "test_domain", .module = test_domain_mod },
            },
        }), .use_llvm = true });
        t.root_module.link_libc = true;
        tsan_step.dependOn(&addTestRun(b, t, &tsan_dcps_test_domain).step);
    }

    // DCPS tests (TSan) — WaitSet thread test, loopback
    const mock_dcps_fixture_mod_tsan = b.createModule(.{
        .root_source_file = b.path("test/support/mock_dcps_fixture.zig"),
        .imports = &.{
            .{ .name = "zzdds", .module = zzdds_mod_tsan },
            .{ .name = "zzdds_generated", .module = generated_dcps_mod_tsan },
        },
    });
    const manual_runtime_mod_tsan = b.createModule(.{
        .root_source_file = b.path("test/support/manual_runtime.zig"),
        .imports = &.{.{ .name = "zzdds", .module = zzdds_mod_tsan }},
    });
    for (dcps_test_files) |src| {
        if (!type_lookup and std.mem.eql(u8, src, "test/dcps/type_lookup_loopback_test.zig")) continue;
        if (!builtin_types and std.mem.eql(u8, src, "test/dcps/builtin_types_test.zig")) continue;
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .sanitize_thread = true,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod_tsan },
                .{ .name = "zzdds_generated", .module = generated_dcps_mod_tsan },
                .{ .name = "zidl_cdr", .module = runtime_tsan.codec },
                .{ .name = "zidl_bindings", .module = runtime_tsan.bindings },
                .{ .name = "test_domain", .module = test_domain_mod },
                .{ .name = "sample_sequence", .module = sample_sequence_mod },
                .{ .name = "mock_dcps_fixture", .module = mock_dcps_fixture_mod_tsan },
                .{ .name = "manual_runtime", .module = manual_runtime_mod_tsan },
            },
        }), .use_llvm = true });
        t.root_module.link_libc = true;
        const run = addTestRun(b, t, &tsan_dcps_test_domain);
        tsan_step.dependOn(&run.step);
        if (std.mem.eql(u8, src, "test/dcps/handle_retirement_test.zig")) {
            b.step("test-handle-retirement-tsan", "Check deferred handle retirement with ThreadSanitizer").dependOn(&run.step);
        }
    }

    // `zig build test-tsan-self-check` — regression guard proving TSan
    // instrumentation can still fail. See test/tsan_self_check.zig and the
    // long comment on zzdds_tests_tsan above for why this matters: Zig
    // 0.16's self-hosted backend once silently no-op'd sanitize_thread, and
    // every TSan job in this repo gave false confidence until that was
    // caught. This binary has a deliberate, blatant, unsynchronized data
    // race that TSan must catch every run; if it ever again goes
    // undetected, this step fails loudly instead of the job quietly
    // degrading back to zero real coverage.
    const tsan_self_check_step = b.step("test-tsan-self-check", "Prove ThreadSanitizer can still catch a real data race (regression guard)");
    const tsan_self_check_exe = b.addExecutable(.{
        .name = "tsan_self_check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/tsan_self_check.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = true,
            .link_libc = true,
        }),
        .use_llvm = true,
    });
    const run_tsan_self_check = b.addRunArtifact(tsan_self_check_exe);
    // halt_on_error=1 is required: TSan's default behavior is to report a
    // race and keep running, so without it the process reaches its own
    // normal (0) exit code regardless of detection, defeating this check.
    // exitcode=66 is an arbitrary but specific marker: it lets this step
    // distinguish "TSan caught the race" (success) from either a clean
    // exit (TSan silently failed to instrument -- the exact regression
    // this step exists to catch) or some unrelated crash.
    run_tsan_self_check.setEnvironmentVariable("TSAN_OPTIONS", "halt_on_error=1:exitcode=66");
    run_tsan_self_check.expectExitCode(66);
    tsan_self_check_step.dependOn(&run_tsan_self_check.step);

    // ── Linked freestanding ELF CI gate (`zig build check-freestanding`) ──────
    //
    // Cross-links a complete freestanding smoke ELF for both Cortex-M33 ARM
    // (`thumb-freestanding-eabihf`) and 32-bit RISC-V (`riscv32-freestanding`),
    // exercising the representative MCU path (clock/entropy/reclaiming bounded
    // allocator, generated typed wrappers, SpdpSedpDiscovery + stub transport,
    // constrained Config, DATA_FRAG write, rt.drive, WaitSet, teardown), then
    // scans both final ELF symbol tables for zero unresolved symbols, zero
    // 64-bit atomic helpers, and zero hosted OS/libc/allocator references
    // (docs/design/platform-abstraction.md#ci-and-validation).
    const check_freestanding_step = b.step(
        "check-freestanding",
        "Cross-link thumb-freestanding-eabihf, riscv32-freestanding, and wasm32-freestanding smoke binaries and verify symbol tables",
    );
    const gen_fs_smoke = b.addRunArtifact(zidl_exe);
    gen_fs_smoke.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
    gen_fs_smoke.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
    gen_fs_smoke.addArgs(&.{ "--no-typeobject-support", "--single-file", "-o" });
    const gen_fs_smoke_dir = gen_fs_smoke.addOutputDirectoryArg("zzdds-freestanding-smoke");
    gen_fs_smoke.addFileArg(b.path("test/freestanding/smoke.idl"));

    const check_elf_exe = b.addExecutable(.{
        .name = "check_freestanding_elf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/freestanding/check_elf.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_check_elf = b.addRunArtifact(check_elf_exe);

    const fs_targets = [_]struct {
        name: []const u8,
        query: std.Target.Query,
    }{
        .{
            .name = "zzdds_smoke_thumb_m33",
            .query = .{
                .cpu_arch = .thumb,
                .os_tag = .freestanding,
                .abi = .eabihf,
                .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
            },
        },
        .{
            .name = "zzdds_smoke_riscv32",
            .query = .{
                .cpu_arch = .riscv32,
                .os_tag = .freestanding,
                .abi = .eabi,
                .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
                .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c }),
            },
        },
        .{
            .name = "zzdds_smoke_wasm32",
            .query = .{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
            },
        },
    };

    const fs_opts = b.addOptions();
    fs_opts.addOption(bool, "config_authoring", config_authoring);
    fs_opts.addOption(bool, "constrained_profile", true);
    fs_opts.addOption(usize, "rtps_scratch_size", 1536);
    fs_opts.addOption(usize, "rtps_max_iovecs", 32);
    fs_opts.addOption(usize, "max_flattened_send", 2048);
    fs_opts.addOption(bool, "ipv4", true);
    fs_opts.addOption(bool, "ipv6", false);
    fs_opts.addOption(bool, "interface_monitor", false);
    fs_opts.addOption(bool, "wire_trace", false);
    fs_opts.addOption(bool, "xtypes", xtypes);
    fs_opts.addOption(bool, "type_lookup", type_lookup);
    fs_opts.addOption(bool, "dynamic_types", dynamic_types);
    fs_opts.addOption(bool, "builtin_types", builtin_types);
    fs_opts.addOption(bool, "content_subscription_profile", false);
    fs_opts.addOption(bool, "debug_allocator", false);
    fs_opts.addOption(bool, "debug_allocator_stack_traces", false);
    fs_opts.addOption(bool, "c_abi", false);
    fs_opts.addOption(bool, "cdr_exports_in_library", false);
    fs_opts.addOption(bool, "typesupport_library", false);
    fs_opts.addOption(bool, "typesupport_dynamic", false);
    fs_opts.addOption(bool, "resource_authoring", false);
    fs_opts.addOption(bool, "resource_construction", false);

    for (fs_targets) |spec| {
        const fs_target = b.resolveTargetQuery(spec.query);
        const fs_codec = b.createModule(.{
            .root_source_file = zidl_dep.path("packages/zidl-cdr/src/root.zig"),
            .target = fs_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
        });
        const fs_bindings = b.createModule(.{
            .root_source_file = zidl_dep.path("packages/zidl-bindings/src/root.zig"),
            .target = fs_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
            .imports = &.{.{ .name = "zidl_cdr", .module = fs_codec }},
        });
        const fs_dcps = b.createModule(.{
            .root_source_file = gen_output_dir.path(b, "dcps.zig"),
            .target = fs_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = fs_codec },
                .{ .name = "zidl_bindings", .module = fs_bindings },
            },
        });
        const fs_ext = b.createModule(.{
            .root_source_file = generated_zzdds_root,
            .target = fs_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = fs_codec },
                .{ .name = "zidl_bindings", .module = fs_bindings },
                .{ .name = "zzdds_generated", .module = fs_dcps },
            },
        });
        const fs_disc = b.createModule(.{
            .root_source_file = gen_rtps_disc_dir.path(b, "rtps_discovery.zig"),
            .target = fs_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = fs_codec },
                .{ .name = "zidl_bindings", .module = fs_bindings },
            },
        });
        const fs_broker = b.createModule(.{
            .root_source_file = broker_gen_path,
            .target = fs_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = fs_codec },
                .{ .name = "zidl_bindings", .module = fs_bindings },
            },
        });
        const fs_zzdds = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = fs_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = fs_codec },
                .{ .name = "zidl_bindings", .module = fs_bindings },
                .{ .name = "zzdds_generated", .module = fs_dcps },
                .{ .name = "zzdds_ext_generated", .module = fs_ext },
                .{ .name = "zzdds_disc_generated", .module = fs_disc },
                .{ .name = "zzdds_broker_generated", .module = fs_broker },
            },
        });
        fs_zzdds.addOptions("build_options", fs_opts);
        fs_dcps.addImport("zzdds_provider", fs_zzdds);
        if (builtin_types) addBuiltinTypes(b, gen_builtin_dir, fs_zzdds);
        fs_ext.addImport("zzdds_provider", fs_zzdds);

        const fs_smoke_types = b.createModule(.{
            .root_source_file = gen_fs_smoke_dir.path(b, "smoke_zzdds.zig"),
            .target = fs_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = fs_codec },
                .{ .name = "zidl_bindings", .module = fs_bindings },
                .{ .name = "zzdds", .module = fs_zzdds },
            },
        });
        const fs_exe = b.addExecutable(.{
            .name = spec.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/freestanding/smoke.zig"),
                .target = fs_target,
                .optimize = .ReleaseSmall,
                .single_threaded = true,
                .link_libc = false,
                .strip = false,
                .imports = &.{
                    .{ .name = "zzdds", .module = fs_zzdds },
                    .{ .name = "smoke_types", .module = fs_smoke_types },
                },
            }),
        });
        fs_exe.entry = .{ .symbol_name = "_start" };
        if (spec.query.cpu_arch == .wasm32) fs_exe.rdynamic = true;
        run_check_elf.addArtifactArg(fs_exe);
    }
    check_freestanding_step.dependOn(&run_check_elf.step);

    // ── WebAssembly runtime module, unit tests, dev relay, and chat example ──
    const zzdds_wasm_mod = b.addModule("zzdds_wasm", .{
        .root_source_file = b.path("wasm_runtime/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = if (freestanding) true else null,
        .link_libc = !freestanding,
        .imports = &.{
            .{ .name = "zzdds", .module = zzdds_mod },
        },
    });

    const wasm_adapter_tests = b.addTest(.{
        .name = "wasm_adapter_test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/wasm/adapter_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod },
                .{ .name = "zzdds_wasm", .module = zzdds_wasm_mod },
            },
        }),
    });
    wasm_adapter_tests.root_module.link_libc = true;
    const run_wasm_adapter_tests = b.addRunArtifact(wasm_adapter_tests);
    const test_wasm_step = b.step("test-wasm", "Run host unit tests for wasm_runtime");
    test_wasm_step.dependOn(&run_wasm_adapter_tests.step);
    test_step.dependOn(&run_wasm_adapter_tests.step);

    const wasm_mod_llvm_safe = b.createModule(.{
        .root_source_file = b.path("wasm_runtime/src/root.zig"),
        .target = target_llvm_safe,
        .imports = &.{
            .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
        },
    });
    const wasm_adapter_tests_llvm = b.addTest(.{
        .name = "wasm_adapter_test",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/wasm/adapter_test.zig"),
            .target = target_llvm_safe,
            .imports = &.{
                .{ .name = "zzdds", .module = zzdds_mod_llvm_safe },
                .{ .name = "zzdds_wasm", .module = wasm_mod_llvm_safe },
            },
        }),
    });
    wasm_adapter_tests_llvm.root_module.link_libc = true;
    emit_tests_llvm_step.dependOn(&b.addInstallArtifact(wasm_adapter_tests_llvm, .{
        .dest_dir = .{ .override = .{ .custom = "tests-llvm" } },
    }).step);

    const wasm_chat_step = b.step("wasm-chat", "Build the wasm32-freestanding chat demo and WebSocket dev relay");
    const wasm_chat_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_chat_opts = b.addOptions();
    wasm_chat_opts.addOption(bool, "config_authoring", config_authoring);
    wasm_chat_opts.addOption(bool, "constrained_profile", false);
    wasm_chat_opts.addOption(usize, "rtps_scratch_size", 6144);
    wasm_chat_opts.addOption(usize, "rtps_max_iovecs", 128);
    wasm_chat_opts.addOption(usize, "max_flattened_send", 65536);
    wasm_chat_opts.addOption(bool, "ipv4", true);
    wasm_chat_opts.addOption(bool, "ipv6", false);
    wasm_chat_opts.addOption(bool, "interface_monitor", false);
    wasm_chat_opts.addOption(bool, "wire_trace", false);
    wasm_chat_opts.addOption(bool, "xtypes", xtypes);
    wasm_chat_opts.addOption(bool, "type_lookup", false);
    wasm_chat_opts.addOption(bool, "content_subscription_profile", false);
    wasm_chat_opts.addOption(bool, "debug_allocator", false);
    wasm_chat_opts.addOption(bool, "debug_allocator_stack_traces", false);
    wasm_chat_opts.addOption(bool, "c_abi", false);
    wasm_chat_opts.addOption(bool, "cdr_exports_in_library", false);
    wasm_chat_opts.addOption(bool, "typesupport_library", false);
    wasm_chat_opts.addOption(bool, "typesupport_dynamic", false);
    wasm_chat_opts.addOption(bool, "resource_authoring", false);
    wasm_chat_opts.addOption(bool, "resource_construction", false);
    wasm_chat_opts.addOption(bool, "builtin_types", builtin_types);
    wasm_chat_opts.addOption(bool, "dynamic_types", false);

    const wc_codec = b.createModule(.{
        .root_source_file = zidl_dep.path("packages/zidl-cdr/src/root.zig"),
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
    });
    const wc_bindings = b.createModule(.{
        .root_source_file = zidl_dep.path("packages/zidl-bindings/src/root.zig"),
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
        .imports = &.{.{ .name = "zidl_cdr", .module = wc_codec }},
    });
    const wc_dcps = b.createModule(.{
        .root_source_file = gen_output_dir.path(b, "dcps.zig"),
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = wc_codec },
            .{ .name = "zidl_bindings", .module = wc_bindings },
        },
    });
    const wc_ext = b.createModule(.{
        .root_source_file = generated_zzdds_root,
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = wc_codec },
            .{ .name = "zidl_bindings", .module = wc_bindings },
            .{ .name = "zzdds_generated", .module = wc_dcps },
        },
    });
    const wc_disc = b.createModule(.{
        .root_source_file = gen_rtps_disc_dir.path(b, "rtps_discovery.zig"),
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = wc_codec },
            .{ .name = "zidl_bindings", .module = wc_bindings },
        },
    });
    const wc_broker = b.createModule(.{
        .root_source_file = broker_gen_path,
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = wc_codec },
            .{ .name = "zidl_bindings", .module = wc_bindings },
        },
    });
    const wc_zzdds = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = wc_codec },
            .{ .name = "zidl_bindings", .module = wc_bindings },
            .{ .name = "zzdds_generated", .module = wc_dcps },
            .{ .name = "zzdds_ext_generated", .module = wc_ext },
            .{ .name = "zzdds_disc_generated", .module = wc_disc },
            .{ .name = "zzdds_broker_generated", .module = wc_broker },
        },
    });
    wc_zzdds.addOptions("build_options", wasm_chat_opts);
    wc_dcps.addImport("zzdds_provider", wc_zzdds);
    if (builtin_types) addBuiltinTypes(b, gen_builtin_dir, wc_zzdds);
    wc_ext.addImport("zzdds_provider", wc_zzdds);

    const wc_wasm_mod = b.createModule(.{
        .root_source_file = b.path("wasm_runtime/src/root.zig"),
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
        .imports = &.{
            .{ .name = "zzdds", .module = wc_zzdds },
        },
    });

    const gen_wasm_chat = b.addRunArtifact(zidl_exe);
    gen_wasm_chat.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
    gen_wasm_chat.addPrefixedFileArg("zzdds=", zidl_plugin_exe.getEmittedBin());
    gen_wasm_chat.addArgs(&.{ "--no-typeobject-support", "--single-file", "-o" });
    const gen_wasm_chat_dir = gen_wasm_chat.addOutputDirectoryArg("zzdds-wasm-chat");
    gen_wasm_chat.addFileArg(b.path("examples/wasm/chat/idl/chat.idl"));

    const wc_chat_types = b.createModule(.{
        .root_source_file = gen_wasm_chat_dir.path(b, "chat_zzdds.zig"),
        .target = wasm_chat_target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = false,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = wc_codec },
            .{ .name = "zidl_bindings", .module = wc_bindings },
            .{ .name = "zzdds", .module = wc_zzdds },
        },
    });

    const wasm_chat_exe = b.addExecutable(.{
        .name = "zzdds_wasm_chat",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/wasm/chat/src/main.zig"),
            .target = wasm_chat_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = false,
            .strip = true,
            .imports = &.{
                .{ .name = "zzdds", .module = wc_zzdds },
                .{ .name = "zzdds_wasm", .module = wc_wasm_mod },
                .{ .name = "chat_types", .module = wc_chat_types },
            },
        }),
    });
    wasm_chat_exe.entry = .disabled;
    wasm_chat_exe.rdynamic = true;

    wasm_chat_step.dependOn(&b.addInstallFileWithDir(wasm_chat_exe.getEmittedBin(), .{ .custom = "wasm-chat" }, "zzdds_wasm_chat.wasm").step);
    wasm_chat_step.dependOn(&b.addInstallFileWithDir(b.path("examples/wasm/chat/web/index.html"), .{ .custom = "wasm-chat" }, "index.html").step);
    wasm_chat_step.dependOn(&b.addInstallFileWithDir(b.path("wasm_runtime/js/zzdds-wasm.js"), .{ .custom = "wasm-chat" }, "zzdds-wasm.js").step);

    if (!freestanding and target.result.os.tag != .windows) {
        const wasm_relay_exe = b.addExecutable(.{
            .name = "zzdds-ws-relay",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/wasm_relay.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        wasm_chat_step.dependOn(&b.addInstallArtifact(wasm_relay_exe, .{}).step);
    }
}

/// The built-in types module for `root`, a zzdds module, built with its
/// target, codec and bindings, imported by `root` as
/// "zzdds_builtin_generated". The generated code imports `root` as "zzdds".
fn addBuiltinTypes(b: *std.Build, dir: std.Build.LazyPath, root: *std.Build.Module) void {
    const m = b.createModule(.{
        .root_source_file = dir.path(b, "builtin_types_zzdds.zig"),
        .target = root.resolved_target,
        .optimize = root.optimize,
        .sanitize_thread = root.sanitize_thread,
        .single_threaded = root.single_threaded,
    });
    m.addImport("zidl_cdr", root.import_table.get("zidl_cdr").?);
    m.addImport("zidl_bindings", root.import_table.get("zidl_bindings").?);
    m.addImport("zzdds", root);
    root.addImport("zzdds_builtin_generated", m);
}
